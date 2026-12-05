import Foundation

@MainActor
struct OpenCodeTests {
    static func run() {
        let response = """
            {"usage":{
                "rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},
                "weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00.000Z"},
                "monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}
            }}
            """
        let now = parseISO("2026-11-21T14:00:00Z")!
        let metrics = openCodeGoMetrics(Data(response.utf8), now: now)
        expectEqual(metrics.map(\.label), ["Session · 5h", "Weekly", "Monthly"])
        expectEqual(metrics.compactMap(\.percent), [30, 100, 50])
        expect(metrics.allSatisfy { $0.detail.hasPrefix("Resets ") })
        expect(openCodeGoMetrics(Data("{}".utf8)).isEmpty)
    }
}
