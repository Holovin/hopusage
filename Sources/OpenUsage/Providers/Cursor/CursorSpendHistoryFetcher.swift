import Foundation

struct CursorSpendHistoryFetcher: Sendable {
    var client: CursorUsageClient
    var store: CursorUsageHistoryStore
    var budget: TimeInterval
    var maxConcurrentDays = 4
    var pageSize = 1000

    private enum DayTaskResult: Sendable {
        case success(key: String, dayStart: Date, day: CursorUsageDay)
        /// Every page arrived, but some events could not be read, so their tokens are missing.
        case partial(key: String, day: CursorUsageDay)
        case failure(reason: FailureReason)
        case deadline
    }

    private enum FailureReason: Sendable {
        case http(Int)
        case request
        case invalidResponse
        case incompletePages

        var logText: String {
            switch self {
            case .http(let status): "HTTP \(status)"
            case .request: "request failed"
            case .invalidResponse: "invalid response"
            case .incompletePages: "incomplete pages"
            }
        }
    }

    func refresh(accessToken: String, userID: String, now: Date) async -> [(dayStart: Date, day: CursorUsageDay)]? {
        var localCalendar = Calendar.current
        localCalendar.timeZone = .current
        let calendar = localCalendar
        let today = calendar.startOfDay(for: now)
        let window = (0..<30).compactMap { offset -> (key: String, start: Date, end: Date, isComplete: Bool)? in
            guard let start = calendar.date(byAdding: .day, value: -offset, to: today),
                  let nextDay = calendar.date(byAdding: .day, value: 1, to: start)
            else {
                return nil
            }
            let end = min(nextDay, now)
            return (
                DailyUsageAccumulator.dayKey(from: start, calendar: calendar),
                start,
                end,
                end == nextDay
            )
        }
        let timeZone = calendar.timeZone.identifier
        var cached = store.load(userID: userID, timeZone: timeZone)
        let windowKeys = Set(window.map(\.key))
        cached = cached.filter { windowKeys.contains($0.key) }
        let daysToFetch = window.enumerated().compactMap { index, day in
            index < 2 || cached[day.key] == nil || cached[day.key]?.isComplete == false ? day : nil
        }

        var failures = 0
        var partialDays = 0
        var successfulDays = 0
        var firstFailure: FailureReason?
        var deadlineHit = false

        await withTaskGroup(of: DayTaskResult.self) { group in
            var nextDayIndex = 0
            var activeDays = 0
            for _ in 0..<min(maxConcurrentDays, daysToFetch.count) {
                let day = daysToFetch[nextDayIndex]
                nextDayIndex += 1
                activeDays += 1
                group.addTask {
                    await fetchDay(
                        accessToken: accessToken,
                        dayKey: day.key,
                        dayStart: day.start,
                        dayEnd: day.end,
                        isComplete: day.isComplete,
                        calendar: calendar
                    )
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(budget))
                return .deadline
            }
            defer { group.cancelAll() }

            while let result = await group.next() {
                switch result {
                case .success(let key, _, let day):
                    activeDays -= 1
                    successfulDays += 1
                    cached[key] = day
                    if nextDayIndex < daysToFetch.count {
                        let nextDay = daysToFetch[nextDayIndex]
                        nextDayIndex += 1
                        activeDays += 1
                        group.addTask {
                            await fetchDay(
                                accessToken: accessToken,
                                dayKey: nextDay.key,
                                dayStart: nextDay.start,
                                dayEnd: nextDay.end,
                                isComplete: nextDay.isComplete,
                                calendar: calendar
                            )
                        }
                    }
                case .partial(let key, var day):
                    activeDays -= 1
                    partialDays += 1
                    // A day with unreadable events is never final. It only fills a gap; an earlier
                    // fully read version of the day stays, and either way the day is asked for again.
                    if cached[key] == nil {
                        day.isComplete = false
                        day.isPartial = true
                        cached[key] = day
                        successfulDays += 1
                    } else if cached[key]?.isComplete == true {
                        cached[key]?.isComplete = false
                        successfulDays += 1
                    }
                    if nextDayIndex < daysToFetch.count {
                        let nextDay = daysToFetch[nextDayIndex]
                        nextDayIndex += 1
                        activeDays += 1
                        group.addTask {
                            await fetchDay(
                                accessToken: accessToken,
                                dayKey: nextDay.key,
                                dayStart: nextDay.start,
                                dayEnd: nextDay.end,
                                isComplete: nextDay.isComplete,
                                calendar: calendar
                            )
                        }
                    }
                case .failure(let reason):
                    activeDays -= 1
                    failures += 1
                    if firstFailure == nil { firstFailure = reason }
                    if nextDayIndex < daysToFetch.count {
                        let nextDay = daysToFetch[nextDayIndex]
                        nextDayIndex += 1
                        activeDays += 1
                        group.addTask {
                            await fetchDay(
                                accessToken: accessToken,
                                dayKey: nextDay.key,
                                dayStart: nextDay.start,
                                dayEnd: nextDay.end,
                                isComplete: nextDay.isComplete,
                                calendar: calendar
                            )
                        }
                    }
                case .deadline:
                    deadlineHit = true
                    group.cancelAll()
                    return
                }
                if activeDays == 0 && nextDayIndex == daysToFetch.count {
                    return
                }
            }
        }

        if failures > 0, let firstFailure {
            AppLog.warn(
                LogTag.plugin("cursor"),
                "usage events: \(failures) day\(failures == 1 ? "" : "s") failed (\(firstFailure.logText))"
            )
        }
        if partialDays > 0 {
            AppLog.warn(
                LogTag.plugin("cursor"),
                "usage events: \(partialDays) day\(partialDays == 1 ? "" : "s") had unreadable events; kept the last full version and will ask again"
            )
        }
        if deadlineHit {
            let missingCount = window.filter { cached[$0.key] == nil }.count
            AppLog.warn(LogTag.plugin("cursor"), "usage events: deadline hit with \(missingCount) of \(window.count) days still missing")
        }

        if successfulDays > 0 {
            store.save(cached, userID: userID, timeZone: timeZone)
        }
        guard window.allSatisfy({ cached[$0.key] != nil }) else { return nil }
        return window.compactMap { day in
            cached[day.key].map { (dayStart: day.start, day: $0) }
        }
    }

    private func fetchDay(
        accessToken: String,
        dayKey: String,
        dayStart: Date,
        dayEnd: Date,
        isComplete: Bool,
        calendar: Calendar
    ) async -> DayTaskResult {
        let endMilliseconds = Int(dayEnd.timeIntervalSince1970 * 1000) - 1
        let end = Date(timeIntervalSince1970: Double(endMilliseconds) / 1000)
        var pageNumber = 1
        var expectedTotal: Int?
        var receivedCount = 0
        var rejectedCount = 0
        var day = CursorUsageDay(models: [:], isComplete: isComplete)

        while true {
            do {
                guard let response = try await client.fetchUsageEventsPage(
                    accessToken: accessToken,
                    start: dayStart,
                    end: end,
                    page: pageNumber,
                    pageSize: pageSize
                ) else {
                    return .failure(reason: .request)
                }
                guard (200..<300).contains(response.statusCode) else {
                    return .failure(reason: .http(response.statusCode))
                }
                let parsed: CursorUsageEventsPage
                do {
                    parsed = try CursorUsageEvents.parsePage(response.body)
                } catch {
                    return .failure(reason: .invalidResponse)
                }
                if let expectedTotal, parsed.totalCount != expectedTotal {
                    return .failure(reason: .incompletePages)
                }
                expectedTotal = parsed.totalCount
                // Rejected events still count toward paging (they were delivered), but their tokens
                // are missing, so the day ends up `partial`, never a finished day.
                let pageEventCount = parsed.events.count + parsed.rejectedEventCount
                receivedCount += pageEventCount
                rejectedCount += parsed.rejectedEventCount
                if parsed.rejectedEventCount > 0 {
                    AppLog.warn(
                        LogTag.plugin("cursor"),
                        "usage events: \(parsed.rejectedEventCount) rejected event\(parsed.rejectedEventCount == 1 ? "" : "s") on one page"
                    )
                }
                if parsed.totalCount == 0 {
                    return pageEventCount == 0
                        ? .success(key: dayKey, dayStart: dayStart, day: day)
                        : .failure(reason: .incompletePages)
                }
                if pageEventCount == 0 && receivedCount < parsed.totalCount {
                    return .failure(reason: .incompletePages)
                }
                for event in parsed.events {
                    let eventDay = DailyUsageAccumulator.dayKey(from: event.date, calendar: calendar)
                    guard eventDay == dayKey else {
                        return .failure(reason: .invalidResponse)
                    }
                    day.add(event.tokens, for: event.model)
                }
                if receivedCount == parsed.totalCount {
                    return rejectedCount > 0
                        ? .partial(key: dayKey, day: day)
                        : .success(key: dayKey, dayStart: dayStart, day: day)
                }
                if receivedCount > parsed.totalCount {
                    return .failure(reason: .incompletePages)
                }
                pageNumber += 1
            } catch {
                return .failure(reason: .request)
            }
        }
    }
}
