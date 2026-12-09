import AVFoundation
import Contacts
import EventKit
import Foundation
#if os(iOS) && canImport(HealthKit)
import HealthKit
#endif

// MARK: - 权限模型

enum AppPermissionKind: String, CaseIterable, Identifiable {
    case microphone
    case camera
    case calendar
    case calendarRead
    case reminders
    case contacts
    case health

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .microphone: return "mic"
        case .camera: return "camera"
        case .calendar: return "calendar"
        case .calendarRead: return "calendar.badge.clock"
        case .reminders: return "bell"
        case .contacts: return "person.crop.circle"
        case .health: return "heart"
        }
    }
}

enum AppPermissionStatus: Equatable {
    case notDetermined
    case denied
    case restricted
    case granted

    var isGranted: Bool {
        self == .granted
    }
}

// MARK: - 权限查询与请求

extension ToolRegistry {

    func authorizationStatus(for kind: AppPermissionKind) -> AppPermissionStatus {
        switch kind {
        case .microphone:
            #if os(iOS)
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted:
                return .granted
            case .denied:
                return .denied
            case .undetermined:
                return .notDetermined
            @unknown default:
                return .restricted
            }
            #else
            // macOS CLI: 无 AVAudioSession, 权限系统不适用
            return .granted
            #endif

        case .camera:
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                return .granted
            case .notDetermined:
                return .notDetermined
            case .denied:
                return .denied
            case .restricted:
                return .restricted
            @unknown default:
                return .restricted
            }

        case .calendar:
            let status = EKEventStore.authorizationStatus(for: .event)
            switch status {
            case .fullAccess, .writeOnly, .authorized:
                return .granted
            case .notDetermined:
                return .notDetermined
            case .denied:
                return .denied
            case .restricted:
                return .restricted
            @unknown default:
                return .restricted
            }

        case .calendarRead:
            let status = EKEventStore.authorizationStatus(for: .event)
            switch status {
            case .fullAccess, .authorized:
                return .granted
            case .writeOnly:
                return .notDetermined
            case .notDetermined:
                return .notDetermined
            case .denied:
                return .denied
            case .restricted:
                return .restricted
            @unknown default:
                return .restricted
            }

        case .reminders:
            let status = EKEventStore.authorizationStatus(for: .reminder)
            switch status {
            case .fullAccess, .authorized:
                return .granted
            case .notDetermined:
                return .notDetermined
            case .denied:
                return .denied
            case .restricted, .writeOnly:
                return .restricted
            @unknown default:
                return .restricted
            }

        case .contacts:
            let status = CNContactStore.authorizationStatus(for: .contacts)
            switch status {
            case .authorized:
                return .granted
            case .limited:
                return .granted
            case .notDetermined:
                return .notDetermined
            case .denied:
                return .denied
            case .restricted:
                return .restricted
            @unknown default:
                return .restricted
            }

        case .health:
            #if os(iOS) && canImport(HealthKit)
            guard HKHealthStore.isHealthDataAvailable() else {
                return .restricted
            }
            return HealthTools.hasRequestedReadAuthorization ? .granted : .notDetermined
            #else
            return .granted
            #endif
        }
    }

    func allPermissionStatuses() -> [AppPermissionKind: AppPermissionStatus] {
        Dictionary(uniqueKeysWithValues: AppPermissionKind.allCases.map {
            ($0, authorizationStatus(for: $0))
        })
    }

    func requestAccess(for kind: AppPermissionKind) async throws -> Bool {
        if let override = permissionRequestOverride {
            return try await override(kind)
        }
        switch kind {
        case .microphone:
            #if os(iOS)
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
            #else
            return true
            #endif
        case .camera:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .calendar:
            return try await withCheckedThrowingContinuation { continuation in
                SystemStores.event.requestWriteOnlyAccessToEvents { granted, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: granted)
                    }
                }
            }
        case .calendarRead:
            return try await withCheckedThrowingContinuation { continuation in
                SystemStores.event.requestFullAccessToEvents { granted, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: granted)
                    }
                }
            }
        case .reminders:
            return try await withCheckedThrowingContinuation { continuation in
                SystemStores.event.requestFullAccessToReminders { granted, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: granted)
                    }
                }
            }
        case .contacts:
            return try await withCheckedThrowingContinuation { continuation in
                SystemStores.contacts.requestAccess(for: .contacts) { granted, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: granted)
                    }
                }
            }
        case .health:
            #if os(iOS) && canImport(HealthKit)
            guard HKHealthStore.isHealthDataAvailable() else {
                return false
            }
            if let error = await HealthTools.requestAllReadAuthorization() {
                throw NSError(
                    domain: "PhoneClaw.HealthPermission",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: error]
                )
            }
            return true
            #else
            return true
            #endif
        }
    }
}
