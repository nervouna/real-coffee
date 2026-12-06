import Foundation

@MainActor
final class BiometricKeyExecutor {
    private var tail: Task<Void, Never>?

    func enqueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) -> Task<T, Error> {
        let previous = tail
        let task = Task.detached(priority: .userInitiated) { () throws -> T in
            await previous?.value
            return try await BlockingWork.run(work)
        }
        tail = Task { _ = await task.result }
        return task
    }

    func settle() async {
        while let current = tail {
            await current.value
            if tail == current {
                return
            }
        }
    }
}
