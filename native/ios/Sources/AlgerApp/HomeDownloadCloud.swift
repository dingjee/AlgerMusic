import AlgerKit
import CloudKit
import Foundation

enum HomeDownloadError: LocalizedError {
    case noPhone, wrongNetwork, wifiPermission, invalidAudio

    var errorDescription: String? {
        switch self {
        case .noPhone: return "请先在 iPhone 的「媒体库 → iPad 送歌」设置家庭 Wi-Fi。"
        case .wrongNetwork: return "请连接已设置的家庭 Wi-Fi。"
        case .wifiPermission: return "请在系统设置中允许 Alger Music 在使用期间访问精确位置，以识别家庭 Wi-Fi。"
        case .invalidAudio: return "没有可保存的完整录音，下次同步将重试。"
        }
    }
}

struct HomeDownloadRequest {
    let recordID: CKRecord.ID
    let song: RemoteSong
}

struct HomeDownloadCloud {
    static let subscriptionID = "home-downloads-v1"
    private static let phoneType = "HomeDownloadPhone"
    private static let requestType = "HomeDownloadRequest"

    private let zone = CKRecordZone(zoneName: "HomeDownloads")
    private let database = CKContainer(identifier: "iCloud.com.alger.music.ios.minimal").privateCloudDatabase

    private var phoneID: CKRecord.ID { id("iphone") }

    func registerPhone(_ deviceID: String) async throws {
        let createZone = CKModifyRecordZonesOperation(recordZonesToSave: [zone], recordZoneIDsToDelete: nil)
        try await perform(createZone) { createZone.modifyRecordZonesResultBlock = $0 }

        let subscription = CKRecordZoneSubscription(zoneID: zone.zoneID, subscriptionID: Self.subscriptionID)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        let subscribe = CKModifySubscriptionsOperation(subscriptionsToSave: [subscription], subscriptionIDsToDelete: nil)
        try await perform(subscribe) { subscribe.modifySubscriptionsResultBlock = $0 }

        let phone = CKRecord(recordType: Self.phoneType, recordID: phoneID)
        phone["deviceID"] = deviceID
        try await save(phone, policy: .allKeys)
    }

    func send(_ song: RemoteSong) async throws {
        let deviceID: String
        do {
            let phone = try await fetch(phoneID)
            guard let target = phone["deviceID"] as? String, !target.isEmpty else { throw HomeDownloadError.noPhone }
            deviceID = target
        } catch let error as CKError where [.zoneNotFound, .unknownItem].contains(error.code) {
            throw HomeDownloadError.noPhone
        }
        let record = CKRecord(recordType: Self.requestType, recordID: id("song-\(deviceID)-\(song.id)"))
        record["deviceID"] = deviceID
        var payload = song.bridgePayload
        payload["album"] = ["id": song.album.id, "name": song.album.name]
        record["track"] = try JSONSerialization.data(withJSONObject: payload)
        do {
            try await save(record, policy: .ifServerRecordUnchanged)
        } catch let error as CKError where error.code == .serverRecordChanged {
            // The deterministic record ID means the song is already queued for this phone.
        }
    }

    func stopReceiving(_ deviceID: String) async throws {
        do {
            let phone = try await fetch(phoneID)
            guard phone["deviceID"] as? String == deviceID else { return }
            phone["deviceID"] = ""
            try await save(phone, policy: .ifServerRecordUnchanged)
        } catch let error as CKError where [.zoneNotFound, .unknownItem, .serverRecordChanged].contains(error.code) {
            // This phone's registration was removed or replaced.
        }
    }

    func requests(for deviceID: String) async throws -> [HomeDownloadRequest] {
        let operation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [zone.zoneID], configurationsByRecordZoneID: nil
        )
        var records: [CKRecord.ID: CKRecord] = [:]
        var failure: Error?
        try await perform(operation) { finish in
            // CloudKit invokes all callbacks for this operation on one serial queue.
            operation.recordWasChangedBlock = { id, result in
                switch result {
                case .success(let record): records[id] = record
                case .failure(let error): failure = error
                }
            }
            operation.recordWithIDWasDeletedBlock = { id, _ in records.removeValue(forKey: id) }
            operation.recordZoneFetchResultBlock = { _, result in
                if case .failure(let error) = result { failure = error }
            }
            operation.fetchRecordZoneChangesResultBlock = { result in
                if let failure { finish(.failure(failure)) }
                else { finish(result) }
            }
        }
        guard records[phoneID]?["deviceID"] as? String == deviceID else { throw HomeDownloadError.noPhone }
        return records.values
            .filter { $0.recordType == Self.requestType && $0["deviceID"] as? String == deviceID }
            .sorted { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
            .compactMap { record in
                guard let data = record["track"] as? Data,
                      let payload = try? JSONSerialization.jsonObject(with: data),
                      let song = RemoteSong.parse(payload) else { return nil }
                return HomeDownloadRequest(recordID: record.recordID, song: song)
            }
    }

    func acknowledge(_ request: HomeDownloadRequest) async throws {
        let operation = CKModifyRecordsOperation(recordsToSave: nil, recordIDsToDelete: [request.recordID])
        do {
            try await perform(operation) { operation.modifyRecordsResultBlock = $0 }
        } catch let error as CKError where error.code == .unknownItem {
            // A previous acknowledgement reached CloudKit before its reply returned.
        }
    }

    private func id(_ name: String) -> CKRecord.ID {
        CKRecord.ID(recordName: name, zoneID: zone.zoneID)
    }

    private func fetch(_ id: CKRecord.ID) async throws -> CKRecord {
        let operation = CKFetchRecordsOperation(recordIDs: [id])
        var record: CKRecord?
        try await perform(operation) { finish in
            operation.perRecordResultBlock = { _, result in record = try? result.get() }
            operation.fetchRecordsResultBlock = finish
        }
        guard let record else { throw HomeDownloadError.noPhone }
        return record
    }

    private func save(_ record: CKRecord, policy: CKModifyRecordsOperation.RecordSavePolicy) async throws {
        let operation = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
        operation.savePolicy = policy
        try await perform(operation) { operation.modifyRecordsResultBlock = $0 }
    }

    private func perform(
        _ operation: CKDatabaseOperation,
        configure: (@escaping (Result<Void, Error>) -> Void) -> Void
    ) async throws {
        try Task.checkCancellation()
        let configuration = CKOperation.Configuration()
        configuration.allowsCellularAccess = false
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        operation.configuration = configuration
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let lock = NSLock()
                var resumed = false
                let finish: (Result<Void, Error>) -> Void = { result in
                    lock.lock()
                    let shouldResume = !resumed
                    resumed = true
                    lock.unlock()
                    guard shouldResume else { return }
                    continuation.resume(with: result.mapError { error in
                        (error as? CKError)?.partialErrorsByItemID?.values.first ?? error
                    })
                }
                configure(finish)
                operation.completionBlock = { [weak operation] in
                    if operation?.isCancelled == true { finish(.failure(CancellationError())) }
                }
                database.add(operation)
            }
        } onCancel: {
            operation.cancel()
        }
        try Task.checkCancellation()
    }
}
