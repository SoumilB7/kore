import Darwin
import Foundation
import Testing

@testable import KoreCore

@Suite("writes to a pipe whose reader went")
struct PipeWriteTests {
    @Test func aWriteToAGoneReaderIsAnError() throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting.noSigPipe()
        #expect(fcntl(writer.fileDescriptor, F_GETNOSIGPIPE) == 1)
        try pipe.fileHandleForReading.close()
        #expect(throws: (any Error).self) { try writer.write(contentsOf: Data("still there?\n".utf8)) }
        try? writer.close()
    }
}
