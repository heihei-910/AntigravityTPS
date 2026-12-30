import Foundation
import Darwin

private struct ZstdInput {
    var source: UnsafeRawPointer?
    var size: Int
    var position: Int
}

private struct ZstdOutput {
    var destination: UnsafeMutableRawPointer?
    var size: Int
    var position: Int
}

@_silgen_name("ZSTD_createDStream") private func createStream() -> OpaquePointer?
@_silgen_name("ZSTD_freeDStream") private func freeStream(_ stream: OpaquePointer) -> Int
@_silgen_name("ZSTD_initDStream") private func initStream(_ stream: OpaquePointer) -> Int
@_silgen_name("ZSTD_decompressStream") private func decompress(_ stream: OpaquePointer, _ output: UnsafeMutablePointer<ZstdOutput>, _ input: UnsafeMutablePointer<ZstdInput>) -> Int
@_silgen_name("ZSTD_isError") private func isError(_ code: Int) -> UInt32

/// Streaming line-by-line Zstandard decompression without inflating the whole log into memory.
public func readZstd(_ url: URL, line: (UnsafeRawBufferPointer) -> Void) throws {
    guard let stream = createStream() else { throw UsageError.message("无法建立压缩日志读取器") }
    defer { _ = freeStream(stream) }
    guard isError(initStream(stream)) == 0 else { throw UsageError.message("压缩日志初始化失败") }
    let source = try Data(contentsOf: url, options: .mappedIfSafe)
    let bufferSize = 131_072
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
    defer { buffer.deallocate() }
    var tail = Data()
    try source.withUnsafeBytes { bytes in
        var input = ZstdInput(source: bytes.baseAddress, size: bytes.count, position: 0)
        var remaining = 1
        while input.position < input.size || remaining != 0 {
            let before = input.position
            var output = ZstdOutput(destination: buffer, size: bufferSize, position: 0)
            remaining = decompress(stream, &output, &input)
            guard isError(remaining) == 0 else { throw UsageError.message("压缩日志数据损坏") }
            guard input.position > before || output.position > 0 else { throw UsageError.message("压缩日志尚未写入完整") }
            var position = 0
            while position < output.position {
                if let newline = memchr(buffer.advanced(by: position), 10, output.position - position) {
                    let end = buffer.distance(to: newline)
                    if tail.isEmpty {
                        line(UnsafeRawBufferPointer(start: buffer.advanced(by: position), count: end - position))
                    } else {
                        tail.append(buffer.advanced(by: position).assumingMemoryBound(to: UInt8.self), count: end - position)
                        tail.withUnsafeBytes(line)
                        tail.removeAll(keepingCapacity: false)
                    }
                    position = end + 1
                } else {
                    tail.append(buffer.advanced(by: position).assumingMemoryBound(to: UInt8.self), count: output.position - position)
                    break
                }
            }
        }
        guard remaining == 0 else { throw UsageError.message("压缩日志尚未写入完整") }
    }
    if !tail.isEmpty { tail.withUnsafeBytes(line) }
}
