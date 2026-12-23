// DocumentsDataService.swift

import BelfryProtocol
import Foundation

/// `documents/1` (see `DocumentsService`) over a `DocumentStore` that the local tier shares. The
/// writer of a device's write is its name and key hash. Offered only to controlOwn.
public final class DocumentsDataService: DataService {
    public let name = DataServiceName.documents
    public let version = DocumentsService.version
    public let store: DocumentStore

    public init(store: DocumentStore) {
        self.store = store
    }

    public var features: [String] { [ServerCapability.documents] }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        let opened = DataOpened(service: name, version: version)
        switch open.topic {
        case DocumentsService.Topic.store:
            if let params = open.params, params != .null, params != .object([:]) {
                throw DataError(code: .badParams, message: "store takes no params")
            }
            return .requestsOnly(opened)
        case DocumentsService.Topic.collection:
            let params: DocumentCollectionParams
            do throws(DocumentStoreError) {
                params = try Self.decode(open.params, "params are {collection}")
                try DocumentStore.checkCollection(params.collection)
            } catch {
                throw error.dataError
            }
            let store = self.store
            let collection = params.collection
            return DataSubscriptionPlan(opened: opened, source: collection, interval: .zero) { store.updates(collection) }
        default:
            throw DataError(code: .unknownRequest, message: "documents/1 topics: store, collection")
        }
    }

    public func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        let names = [DocumentsService.Request.list, DocumentsService.Request.get, DocumentsService.Request.put,
                     DocumentsService.Request.delete]
        guard names.contains(request.name) else {
            throw DataError(code: .unknownRequest, message: "documents/1 requests: list, get, put, delete")
        }
        let writer = DocumentWriter.device(name: caller.device.name, keyHash: caller.device.pin.hex)
        let value: any Encodable & Sendable
        do throws(DocumentStoreError) {
            switch request.name {
            case DocumentsService.Request.list:
                let params: DocumentCollectionParams = try Self.decode(request.params, "params are {collection}")
                value = try await store.list(params.collection)
            case DocumentsService.Request.get:
                let params: DocumentParams = try Self.decode(request.params, "params are {collection, id}")
                value = try await store.get(params.collection, params.id)
            case DocumentsService.Request.put:
                let params: DocumentPutParams = try Self.decode(
                    request.params, "params are {collection, id, body, summary?, ifRevision? | ifAbsent?, writeId}")
                value = try await store.put(params, by: writer)
            default:
                let params: DocumentDeleteParams = try Self.decode(request.params, "params are {collection, id, ifRevision, writeId}")
                value = try await store.delete(params, by: writer)
            }
        } catch {
            throw error.dataError
        }
        do {
            return try JSONValue(encoding: value)
        } catch {
            throw DataError(code: .failed)
        }
    }

    private static func decode<Params: Decodable>(_ params: JSONValue?, _ message: String) throws(DocumentStoreError) -> Params {
        do {
            return try (params ?? .object([:])).decode(Params.self)
        } catch {
            throw .invalid(message)
        }
    }
}
