// LifeTimelineApp.swift
// Paste into Swift Playgrounds (iPad/iPhone) or Xcode and run on a real device.
//
// Required Info.plist keys (add in project Signing & Capabilities / Info tab):
//   NSHealthShareUsageDescription     = "Analyze your Health data on-device."
//   NSPhotoLibraryUsageDescription    = "Read photo timestamps and GPS to build your timeline."
//   NSCalendarsUsageDescription       = "Show your calendar events alongside other data."
//   NSContactsUsageDescription        = "(optional) Enrich events with contacts."
//   NSLocationWhenInUseUsageDescription = "Show nearby places on your timeline map."
//
// Capabilities: enable HealthKit.
//
// Bundle dashboard.html alongside this file (drag it into the Xcode project, "Copy if needed").
// Swift Playgrounds: add dashboard.html as a resource in the App project.

import SwiftUI
import WebKit
import HealthKit
import Photos
import EventKit
import CoreLocation

// MARK: - App entry

@main
struct LifeTimelineApp: App {
    var body: some Scene {
        WindowGroup {
            RootView().ignoresSafeArea()
        }
    }
}

struct RootView: View {
    var body: some View {
        WebShell().ignoresSafeArea()
    }
}

// MARK: - Web shell

struct WebShell: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        config.defaultWebpagePreferences = prefs
        config.allowsInlineMediaPlayback = true

        let controller = WKUserContentController()
        controller.addScriptMessageHandler(Bridge.shared, contentWorld: .page, name: "bridge")
        config.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false

        if let url = Bundle.main.url(forResource: "dashboard", withExtension: "html") {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            // Fallback: if not bundled, load a local inline placeholder.
            webView.loadHTMLString("<h3 style='font-family:-apple-system;color:white;background:#111;padding:20px'>dashboard.html not found in bundle. Add the file to your project resources.</h3>", baseURL: nil)
        }
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Bridge

final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = Bridge()
    let hk = HKHealthStore()
    let events = EKEventStore()

    // MARK: Entry

    func userContentController(_ ucc: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            replyHandler(nil, "bad-message")
            return
        }

        Task {
            do {
                let result: Any = try await dispatch(type: type, body: body)
                replyHandler(Bridge.jsonString(result), nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        }
    }

    private func dispatch(type: String, body: [String: Any]) async throws -> Any {
        switch type {
        case "requestPermissions": return try await requestPermissions()
        case "steps":     return try await fetchSteps(range(body))
        case "heartRate": return try await fetchHeartRate(range(body))
        case "sleep":     return try await fetchSleep(range(body))
        case "workouts":  return try await fetchWorkouts(range(body))
        case "events":    return try await fetchEvents(range(body))
        case "photos":    return try await fetchPhotos(range(body))
        case "llm":       return try await runFoundationModel(body)
        default: throw NSError(domain: "bridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "unknown type \(type)"])
        }
    }

    private func range(_ body: [String: Any]) -> (Date, Date) {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let start = (body["start"] as? String).flatMap { f.date(from: $0) } ?? Date(timeIntervalSinceNow: -86400)
        let end = (body["end"] as? String).flatMap { f.date(from: $0) } ?? Date()
        return (start, end)
    }

    // MARK: Permissions

    private func requestPermissions() async throws -> [String: Bool] {
        var result: [String: Bool] = [:]

        if HKHealthStore.isHealthDataAvailable() {
            let types: Set<HKObjectType> = [
                HKObjectType.quantityType(forIdentifier: .stepCount)!,
                HKObjectType.quantityType(forIdentifier: .heartRate)!,
                HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!,
                HKObjectType.workoutType(),
            ]
            try await hk.requestAuthorization(toShare: [], read: types)
            result["health"] = true
        }

        let photo = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        result["photos"] = (photo == .authorized || photo == .limited)

        if #available(iOS 17.0, *) {
            let cal = try? await events.requestFullAccessToEvents()
            result["calendar"] = (cal == true)
        } else {
            let cal: Bool = await withCheckedContinuation { c in
                self.events.requestAccess(to: .event) { ok, _ in c.resume(returning: ok) }
            }
            result["calendar"] = cal
        }
        return result
    }

    // MARK: Health queries

    private func fetchSteps(_ range: (Date, Date)) async throws -> [[String: Any]] {
        let type = HKQuantityType.quantityType(forIdentifier: .stepCount)!
        let predicate = HKQuery.predicateForSamples(withStart: range.0, end: range.1)
        let interval = DateComponents(hour: 1)
        let anchor = Calendar.current.date(bySettingHour: 0, minute: 0, second: 0, of: range.0)!

        return try await withCheckedThrowingContinuation { cont in
            let q = HKStatisticsCollectionQuery(quantityType: type,
                                                quantitySamplePredicate: predicate,
                                                options: .cumulativeSum,
                                                anchorDate: anchor,
                                                intervalComponents: interval)
            q.initialResultsHandler = { _, results, err in
                if let err = err { cont.resume(throwing: err); return }
                var out: [[String: Any]] = []
                results?.enumerateStatistics(from: range.0, to: range.1) { stat, _ in
                    let v = stat.sumQuantity()?.doubleValue(for: .count()) ?? 0
                    out.append(["t": stat.startDate.timeIntervalSince1970 * 1000, "v": Int(v)])
                }
                cont.resume(returning: out)
            }
            self.hk.execute(q)
        }
    }

    private func fetchHeartRate(_ range: (Date, Date)) async throws -> [[String: Any]] {
        let type = HKQuantityType.quantityType(forIdentifier: .heartRate)!
        let predicate = HKQuery.predicateForSamples(withStart: range.0, end: range.1)
        let unit = HKUnit.count().unitDivided(by: .minute())
        return try await withCheckedThrowingContinuation { cont in
            let q = HKSampleQuery(sampleType: type, predicate: predicate,
                                  limit: HKObjectQueryNoLimit,
                                  sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]) { _, samples, err in
                if let err = err { cont.resume(throwing: err); return }
                let pts = (samples as? [HKQuantitySample] ?? []).map { s -> [String: Any] in
                    ["t": s.startDate.timeIntervalSince1970 * 1000,
                     "v": Int(s.quantity.doubleValue(for: unit).rounded())]
                }
                cont.resume(returning: pts)
            }
            self.hk.execute(q)
        }
    }

    private func fetchSleep(_ range: (Date, Date)) async throws -> [[String: Any]] {
        let type = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)!
        let predicate = HKQuery.predicateForSamples(withStart: range.0, end: range.1)
        return try await withCheckedThrowingContinuation { cont in
            let q = HKSampleQuery(sampleType: type, predicate: predicate,
                                  limit: HKObjectQueryNoLimit,
                                  sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]) { _, samples, err in
                if let err = err { cont.resume(throwing: err); return }
                let asleep: Set<Int> = [
                    HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                    HKCategoryValueSleepAnalysis.asleepDeep.rawValue,
                    HKCategoryValueSleepAnalysis.asleepREM.rawValue,
                    HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue,
                ]
                let pts = (samples as? [HKCategorySample] ?? [])
                    .filter { asleep.contains($0.value) }
                    .map { s -> [String: Any] in
                        ["t": s.startDate.timeIntervalSince1970 * 1000,
                         "end": s.endDate.timeIntervalSince1970 * 1000]
                    }
                cont.resume(returning: pts)
            }
            self.hk.execute(q)
        }
    }

    private func fetchWorkouts(_ range: (Date, Date)) async throws -> [[String: Any]] {
        let predicate = HKQuery.predicateForSamples(withStart: range.0, end: range.1)
        return try await withCheckedThrowingContinuation { cont in
            let q = HKSampleQuery(sampleType: HKObjectType.workoutType(),
                                  predicate: predicate,
                                  limit: HKObjectQueryNoLimit,
                                  sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]) { _, samples, err in
                if let err = err { cont.resume(throwing: err); return }
                let pts = (samples as? [HKWorkout] ?? []).map { w -> [String: Any] in
                    ["t": w.startDate.timeIntervalSince1970 * 1000,
                     "end": w.endDate.timeIntervalSince1970 * 1000,
                     "type": Self.workoutName(w.workoutActivityType)]
                }
                cont.resume(returning: pts)
            }
            self.hk.execute(q)
        }
    }

    private static func workoutName(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .running: return "Run"
        case .walking: return "Walk"
        case .cycling: return "Cycle"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "Strength"
        case .yoga: return "Yoga"
        case .hiking: return "Hike"
        case .swimming: return "Swim"
        case .highIntensityIntervalTraining: return "HIIT"
        case .rowing: return "Row"
        case .elliptical: return "Elliptical"
        default: return "Workout"
        }
    }

    // MARK: Calendar

    private func fetchEvents(_ range: (Date, Date)) async throws -> [[String: Any]] {
        let cals = events.calendars(for: .event)
        let p = events.predicateForEvents(withStart: range.0, end: range.1, calendars: cals)
        return events.events(matching: p).map { e in
            ["t": e.startDate.timeIntervalSince1970 * 1000,
             "end": e.endDate.timeIntervalSince1970 * 1000,
             "title": e.title ?? ""]
        }
    }

    // MARK: Photos

    private func fetchPhotos(_ range: (Date, Date)) async throws -> [[String: Any]] {
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@",
                                     range.0 as NSDate, range.1 as NSDate)
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let assets = PHAsset.fetchAssets(with: .image, options: opts)
        var out: [[String: Any]] = []
        assets.enumerateObjects { a, _, _ in
            guard let d = a.creationDate else { return }
            var row: [String: Any] = ["t": d.timeIntervalSince1970 * 1000]
            if let loc = a.location {
                row["lat"] = loc.coordinate.latitude
                row["lon"] = loc.coordinate.longitude
            }
            out.append(row)
        }
        return out
    }

    // MARK: On-device LLM (iOS 18+ Foundation Models)

    private func runFoundationModel(_ body: [String: Any]) async throws -> String {
        let system = (body["system"] as? String) ?? ""
        let user = (body["user"] as? String) ?? ""
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return try await FoundationModelRunner.run(system: system, user: user)
        }
        #endif
        throw NSError(domain: "bridge", code: 42,
                      userInfo: [NSLocalizedDescriptionKey: "Foundation Models unavailable on this device/OS. Use the Ollama or OpenAI-compatible option in settings."])
    }

    // MARK: JSON helper

    static func jsonString(_ obj: Any) -> String {
        if let s = obj as? String { return s }
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let s = String(data: data, encoding: .utf8) else {
            return "null"
        }
        return s
    }
}

// MARK: - Foundation Models wrapper (iOS 26+ / Apple Intelligence)
// Isolated behind availability so the file still compiles on older SDKs.

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, *)
enum FoundationModelRunner {
    static func run(system: String, user: String) async throws -> String {
        let session = LanguageModelSession(instructions: system)
        let response = try await session.respond(to: user)
        return response.content
    }
}
#endif
