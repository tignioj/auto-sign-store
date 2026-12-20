import Foundation
import Testing
@testable import AutoSignStoreCore

@Test func acceptsOnlyLocalServerAddresses() throws {
    for value in ["http://192.168.1.10:8091", "http://10.0.0.1:8091", "http://172.16.0.1:8091", "http://Mac.local:8091", "http://Mac.local.:8091", "http://[fd12::1]:8091", "http://localhost:8091"] {
        #expect(throws: Never.self) { try ServerAddress.parse(value) }
    }
    for value in ["https://example.com", "file:///tmp/test", "http://8.8.8.8:8091", "http://192.168.1.999", "http://172.32.0.1", "http://192.168.1.1/path", "http://user:pass@Mac.local", "http://Mac.local?token=secret", "http://Mac.local#fragment", "http://Mac.local:0", "http://Mac.local:65536"] {
        #expect(throws: StoreClientError.self) { try ServerAddress.parse(value) }
    }
}

@Test func expiryNeverClaimsExtraValidity() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    func app(_ interval: Double) -> StoreApp {
        StoreApp(id: "app", deviceUDID: "phone", name: "App", bundleIdentifier: "test.app", version: "1",
                 expiration: now.addingTimeInterval(interval), refreshedAt: now, isStore: false)
    }
    #expect(app(-1).remainingDays(at: now) == 0)
    #expect(app(0).remainingDays(at: now) == 0)
    #expect(app(1).remainingDays(at: now) == 1)
    #expect(app(86_401).remainingDays(at: now) == 2)
}

private final class MockProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct ClientContractTests {
    func client() throws -> StoreClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProtocol.self]
        return try StoreClient(address: "http://Mac.local:8091", token: " test-token ", session: URLSession(configuration: config))
    }

    @Test func authenticatesAndDecodesSnapshot() async throws {
        MockProtocol.handler = { request in
            #expect(request.url?.path == "/v1/status")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            #expect(request.httpMethod == "GET")
            return (200, Data(#"{"protocolVersion":1,"serverName":"Mac","devices":[],"apps":[],"recentJobs":[]}"#.utf8))
        }
        let result = try await client().snapshot()
        #expect(result.serverName == "Mac")
    }

    @Test func rejectsUnsupportedProtocolVersion() async throws {
        MockProtocol.handler = { _ in
            (200, Data(#"{"protocolVersion":2,"serverName":"Mac","devices":[],"apps":[],"recentJobs":[]}"#.utf8))
        }
        await #expect(throws: StoreClientError.self) { try await client().snapshot() }
    }

    @Test func propagatesAuthenticationAndServerErrors() async throws {
        MockProtocol.handler = { _ in (401, Data(#"{"message":"secret"}"#.utf8)) }
        do { _ = try await client().snapshot(); Issue.record("Expected authentication failure") }
        catch { #expect(error.localizedDescription == L10n.tr("error.unauthorized")) }
        MockProtocol.handler = { _ in (409, Data(#"{"message":"Mac 正在刷新应用"}"#.utf8)) }
        do { _ = try await client().snapshot(); Issue.record("Expected busy error") }
        catch { #expect(error.localizedDescription == "Mac 正在刷新应用") }
    }

    @Test func rejectsInvalidJobPathBeforeNetworkRequest() async throws {
        MockProtocol.handler = { _ in Issue.record("Must not perform network request"); return (200, Data()) }
        await #expect(throws: StoreClientError.self) { try await client().job("../../v1/status") }
    }

    @Test func postsStableRequestIDForSelfRefreshRecovery() async throws {
        let requestID = UUID().uuidString
        let jobID = UUID().uuidString
        MockProtocol.handler = { request in
            #expect(request.url?.path == "/v1/refresh")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            let stream = try #require(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            let input = try StoreJSON.decoder().decode(RefreshRequest.self, from: data)
            #expect(input.requestID == requestID)
            #expect(input.appIDs == ["regular-app", "store-app"])
            let job = RefreshJob(id: jobID, requestID: requestID, deviceUDID: "phone", state: .queued,
                                 items: [], createdAt: Date(), updatedAt: Date())
            return (202, try StoreJSON.encoder().encode(job))
        }
        let result = try await client().refresh(RefreshRequest(requestID: requestID, deviceUDID: "phone", appIDs: ["regular-app", "store-app"]))
        #expect(result.requestID == requestID)
        #expect(result.id == jobID)
    }

    @Test func incompleteResponseIsNotASuccess() async throws {
        MockProtocol.handler = { _ in (200, Data(#"{"protocolVersion":1}"#.utf8)) }
        await #expect(throws: DecodingError.self) { try await client().snapshot() }
    }
}

@Test func pendingRequestSurvivesNewClientInstanceAndPreservesOtherServers() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = RefreshJournal(directory: folder)
    #expect(try first.load(for: "http://one.local:8091") == nil)
    let id = UUID().uuidString
    try first.save(id, for: "http://one.local:8091")
    let second = RefreshJournal(directory: folder)
    #expect(try second.load(for: "http://one.local:8091") == id)
    try second.save("another", for: "http://two.local:8091")
    #expect(try first.load(for: "http://one.local:8091") == id)
    #expect(try first.load(for: "http://two.local:8091") == "another")
}

extension ClientContractTests {
    @Test func checksUpdatesWithAuthenticationAndDecodesVersionAndCheckFailures() async throws {
        MockProtocol.handler = { request in
            #expect(request.url?.path == "/v1/updates/check")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            return (200, Data(#"{"protocolVersion":1,"serverName":"Mac","devices":[],"apps":[],"recentJobs":[],"capabilities":["updates"],"availableUpdates":[{"id":"app","deviceUDID":"phone","name":"Demo","installedVersion":"1.0","version":"2.0","buildVersion":"20","sourceURL":"https://source.test/apps.json","bundleIdentifier":"com.publisher.demo","checkedAt":"2026-10-14T12:00:00Z"}],"sourceCheck":{"automatic":true,"interval":1800,"checkedAt":"2026-10-14T12:00:00Z","isChecking":false,"errors":{"https://other.test/apps.json":"offline"}}}"#.utf8))
        }
        let snapshot = try await client().checkUpdates()
        #expect(snapshot.availableUpdates?.first?.displayVersion == "2.0 (20)")
        #expect(snapshot.sourceCheck?.errors.count == 1)
        #expect(snapshot.sourceCheck?.interval == 1_800)
    }

    @Test func postsOneBatchUpdateWithStableRequestAndRestoresItsKind() async throws {
        let input = RefreshRequest(requestID: UUID().uuidString, deviceUDID: "phone", appIDs: ["demo", "store"])
        MockProtocol.handler = { request in
            #expect(request.url?.path == "/v1/updates")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            let sent = try StoreJSON.decoder().decode(RefreshRequest.self, from: requestData(request))
            #expect(sent.requestID == input.requestID)
            #expect(sent.appIDs == input.appIDs)
            let job = RefreshJob(id: UUID().uuidString, requestID: input.requestID, deviceUDID: input.deviceUDID,
                state: .queued, items: [], createdAt: Date(), updatedAt: Date(), updateRequest: input)
            return (202, try StoreJSON.encoder().encode(job))
        }
        let job = try await client().updateApps(input)
        #expect(job.updateRequest?.requestID == input.requestID)
        #expect(job.installRequest == nil)
    }

    @Test func oldServersRemainCompatibleWithoutSourceCapabilities() async throws {
        MockProtocol.handler = { _ in
            (200, Data(#"{"protocolVersion":1,"serverName":"Old Mac","devices":[],"apps":[],"recentJobs":[]}"#.utf8))
        }
        let snapshot = try await client().snapshot()
        #expect(snapshot.capabilities == nil)
        #expect(snapshot.availableUpdates == nil)
        #expect(snapshot.sourceCheck == nil)
    }

    @Test func sourceAPIUsesAuthAndReturnsNormalizedCatalog() async throws {
        MockProtocol.handler = { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            #expect(["/v1/sources", "/v1/sources/refresh", "/v1/sources/remove"].contains(request.url?.path))
            if request.httpMethod == "POST" {
                let input = try StoreJSON.decoder().decode(StoreSourceRequest.self, from: requestData(request))
                #expect(input.url == "https://source.test/apps.json")
            }
            return (200, Data(#"[{"url":"https://source.test/apps.json","updatedAt":"2026-10-14T12:00:00Z","catalog":{"name":"Demo Source","apps":[{"name":"Demo","bundleIdentifier":"com.example.demo","versions":[{"version":"2","downloadURL":"https://source.test/demo.ipa"}]}]}}]"#.utf8))
        }
        let api = try client()
        #expect(try await api.sources().first?.catalog.name == "Demo Source")
        #expect(try await api.saveSource("https://source.test/apps.json").first?.catalog.apps.first?.latestVersion?.version == "2")
        #expect(try await api.saveSource("https://source.test/apps.json", refresh: true).count == 1)
        #expect(try await api.removeSource("https://source.test/apps.json").count == 1)
    }

    @Test func githubSourcePreservesSubscriptionAndEmbeddedIcon() async throws {
        let repository = "https://github.com/owner/Demo"
        MockProtocol.handler = { request in
            let input = try StoreJSON.decoder().decode(StoreSourceRequest.self, from: requestData(request))
            #expect(input.url == repository + "/releases/latest")
            let catalog = """
            [{"url":"\(repository)","updatedAt":"2026-10-14T12:00:00Z","catalog":{"name":"owner/Demo",
            "apps":[{"name":"Demo","bundleIdentifier":"com.example.demo","iconPNG":"AQID",
            "versions":[{"version":"2","downloadURL":"\(repository)/releases/download/v2/Demo.ipa"}]}]}}]
            """
            return (200, Data(catalog.utf8))
        }
        let sources = try await client().saveSource(repository + "/releases/latest")
        #expect(sources.first?.id == repository)
        #expect(sources.first?.catalog.apps.first?.iconPNG == Data([1, 2, 3]))
    }

    @Test(arguments: [nil, true, false] as [Bool?])
    func installContractPreservesSourceAndMemoryChoiceForRecovery(memory: Bool?) async throws {
        let input = StoreInstallRequest(requestID: UUID().uuidString, deviceUDID: "phone", sourceURL: "https://source.test/apps.json",
                                        bundleIdentifier: "com.example.demo", increasedMemoryLimit: memory)
        MockProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/v1/install")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            #expect(try StoreJSON.decoder().decode(StoreInstallRequest.self, from: requestData(request)) == input)
            let job = RefreshJob(id: UUID().uuidString, requestID: input.requestID, deviceUDID: input.deviceUDID,
                state: .queued, items: [], createdAt: Date(), updatedAt: Date(), installRequest: input)
            return (202, try StoreJSON.encoder().encode(job))
        }
        let result = try await client().install(input)
        #expect(result.installRequest == input)
    }

    @Test func sourceAndInstallFailuresPropagateToCaller() async throws {
        MockProtocol.handler = { _ in (409, Data(#"{"message":"Mac 正在处理任务"}"#.utf8)) }
        await #expect(throws: StoreClientError.self) { try await client().saveSource("https://source.test/apps.json") }
        let input = StoreInstallRequest(requestID: UUID().uuidString, deviceUDID: "phone", sourceURL: "https://source.test/apps.json", bundleIdentifier: "com.example.demo")
        await #expect(throws: StoreClientError.self) { try await client().install(input) }
    }
}

private func requestData(_ request: URLRequest) throws -> Data {
    if let body = request.httpBody { return body }
    let stream = try #require(request.httpBodyStream)
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while stream.hasBytesAvailable {
        let read = stream.read(&buffer, maxLength: buffer.count)
        if read <= 0 { break }
        data.append(buffer, count: read)
    }
    return data
}

@Test func legacyRefreshJobsDecodeAfterInstallSupportIsAdded() throws {
    let json = #"{"id":"id","requestID":"request","deviceUDID":"phone","state":"completed","items":[],"createdAt":"2026-10-14T12:00:00Z","updatedAt":"2026-10-14T12:00:00Z"}"#
    let job = try StoreJSON.decoder().decode(RefreshJob.self, from: Data(json.utf8))
    #expect(job.installRequest == nil)
    #expect(job.updateRequest == nil)
    #expect(job.state == .completed)
}

@Test func installedAppsWithoutBuildMetadataRemainReadable() throws {
    let json = #"{"id":"app","deviceUDID":"phone","name":"App","bundleIdentifier":"com.example.app","version":"1.0","expiration":"2026-10-14T12:00:00Z","refreshedAt":"2026-10-14T12:00:00Z","isStore":false}"#
    let app = try StoreJSON.decoder().decode(StoreApp.self, from: Data(json.utf8))
    #expect(app.buildVersion == nil)
    #expect(app.version == "1.0")
}

extension ClientContractTests {
    @Test(arguments: [nil, true, false] as [Bool?])
    func uploadsSelectedIPAWithDeviceAndStableRequestID(memory: Bool?) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("应用 100%.IPA")
        let package = Data(repeating: 0x41, count: 80 * 1024)
        try package.write(to: file)
        let id = UUID().uuidString
        MockProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/v1/install/ipa")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            #expect(request.value(forHTTPHeaderField: "Content-Length") == String(package.count))
            #expect(request.value(forHTTPHeaderField: "X-Request-ID") == id)
            #expect(request.value(forHTTPHeaderField: "X-Device-UDID") == "ipad")
            #expect(request.value(forHTTPHeaderField: "X-Increased-Memory-Limit") == memory.map { String($0) })
            #expect(request.value(forHTTPHeaderField: "X-IPA-Filename")?.removingPercentEncoding == file.lastPathComponent)
            let job = RefreshJob(id: UUID().uuidString, requestID: id, deviceUDID: "ipad", state: .queued,
                                 items: [], createdAt: Date(), updatedAt: Date(), uploadedIPA: StoreUploadedIPA(sha256: "digest"))
            return (202, try StoreJSON.encoder().encode(job))
        }
        let job = try await client().installIPA(at: file, requestID: id, deviceUDID: "ipad", increasedMemoryLimit: memory)
        #expect(job.requestID == id && job.uploadedIPA?.sha256 == "digest")
        #expect(job.statusTitle(locale: Locale(identifier: "en")) == L10n.string("task.queued.install", locale: Locale(identifier: "en")))
        #expect(try Data(contentsOf: file) == package)
    }

    @Test func rejectsUnsuitableFilesBeforeUpload() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        MockProtocol.handler = { _ in Issue.record("Invalid packages must be rejected before uploading"); return (500, Data()) }
        let wrongType = folder.appendingPathComponent("other.zip")
        let empty = folder.appendingPathComponent("empty.ipa")
        let large = folder.appendingPathComponent("large.ipa")
        try Data([42]).write(to: wrongType)
        try Data().write(to: empty)
        try Data().write(to: large)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 4_294_967_297)
        try handle.close()
        for file in [wrongType, empty, large, folder.appendingPathComponent("missing.ipa")] {
            await #expect(throws: StoreClientError.self) { try await client().installIPA(at: file, requestID: UUID().uuidString, deviceUDID: "ipad") }
        }
    }
}
