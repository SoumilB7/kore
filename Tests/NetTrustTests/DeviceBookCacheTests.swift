import Foundation
import Testing
import KoreTrust

@Suite("device book cache")
struct DeviceBookCacheTests {
    @Test func readsAgainOnlyWhenTheFileChangesAndKeepsTheLastGoodRead() throws {
        let folder = try TestKit.scratch("cache")
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = DeviceBook(url: folder.appendingPathComponent("devices.json"))
        let cache = DeviceBookCache(book)
        #expect(cache.read() == .empty)
        let phone = TestKit.record(kind: .phone, abilities: [.read, .ask], key: SoftwareIdentity())
        try book.update { $0 = [phone] }
        #expect(cache.read().devices == [phone])
        try PrivateFile.write(Data("{".utf8), to: book.url)
        #expect(cache.read().devices == [phone])
        try PrivateFile.write(try TrustJSON.encoder().encode(DeviceBook.Contents(rev: 9, devices: [])), to: book.url)
        #expect(cache.read() == DeviceBook.Contents(rev: 9, devices: []))
        try FileManager.default.removeItem(at: book.url)
        #expect(cache.read() == .empty)
    }
}
