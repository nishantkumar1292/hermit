import Foundation

/// A write wakes the chat even if macOS delays the background poll. Keep one pending update per burst.
enum AgentTranscriptUpdates {
    static func observe(path: String?, poll: Duration?, refresh: @MainActor @Sendable () async -> Void) async {
        let (events, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watcher = path.flatMap(AgentConversation.openHistoryFile).map { file in
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: file.fileDescriptor, eventMask: [.write, .rename, .delete], queue: .global(qos: .utility)
            )
            source.setEventHandler { changes.yield(()) }
            source.setCancelHandler { try? file.close() }
            source.resume()
            return source
        }
        // The process can switch to a new transcript without writing to the old one.
        let timer = Task {
            guard let poll else { return }
            while !Task.isCancelled {
                try await Task.sleep(for: poll)
                changes.yield(())
            }
        }
        defer {
            timer.cancel()
            watcher?.cancel()
        }
        await refresh()
        for await _ in events {
            guard !Task.isCancelled else { return }
            await refresh()
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch { return }
        }
    }
}
