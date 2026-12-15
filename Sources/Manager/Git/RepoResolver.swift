import Foundation
import ManagerKit

/// Maps directories to their git repo root, asynchronously and cached.
/// `cd` between folders of the same repo costs one `git rev-parse` per folder, once.
final class RepoResolver {
    static let shared = RepoResolver()

    private var cache: [String: String?] = [:]   // main only
    private var order: [String] = []             // FIFO eviction
    private let maxEntries = 256
    private let queue = DispatchQueue(label: "manager.repo-resolver", qos: .utility)

    /// Calls `completion` on main with the repo root containing `dir` (nil if none).
    func root(for dir: String, _ completion: @escaping (String?) -> Void) {
        if let hit = cache[dir] { return completion(hit) }
        queue.async {
            let root = GitRepo.root(for: dir)
            DispatchQueue.main.async {
                self.store(dir, root)
                completion(root)
            }
        }
    }

    /// Forget a directory (e.g. after `git init` in it).
    func invalidate(_ dir: String) { cache[dir] = nil }

    private func store(_ dir: String, _ root: String?) {
        if cache[dir] == nil { order.append(dir) }
        cache[dir] = .some(root)
        while order.count > maxEntries { cache[order.removeFirst()] = nil }
    }
}
