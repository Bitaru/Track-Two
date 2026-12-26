import Foundation

/// A native grant can continue only the action that opened its prompt. No external refresh calls this.
@MainActor final class TrackTwoMicrophoneIntent {
    private let read: @MainActor () throws -> PermissionSnapshot
    private let ask: @MainActor () async throws -> PermissionSnapshot
    private weak var model: ListeningModel?
    private var task: Task<Void, Never>?

    init(read: @escaping @MainActor () throws -> PermissionSnapshot,
         ask: @escaping @MainActor () async throws -> PermissionSnapshot) {
        self.read = read
        self.ask = ask
    }

    func request(for model: ListeningModel, isCurrent: @escaping () -> Bool,
                 resolved: @escaping (Bool) -> Void) {
        guard task == nil, !model.stopped, model.supportsConversation,
              model.microphoneStatus == .notDetermined else { return }
        self.model = model
        model.requestingMicrophone = true
        task = Task { [weak self, weak model] in
            guard let self, let model, !Task.isCancelled else { return }
            var status = (try? await self.ask().status) ?? .unknown
            guard !Task.isCancelled else { return }
            let current = isCurrent()
            guard !Task.isCancelled else { return }
            self.task = nil
            self.model = nil
            model.requestingMicrophone = false
            guard current, !model.stopped else { return }
            if status == .authorized { status = (try? self.read().status) ?? .unknown }
            model.microphoneStatus = status == .notDetermined ? .unknown : status
            resolved(model.microphoneAllowed)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        model?.requestingMicrophone = false
        model = nil
    }
}
