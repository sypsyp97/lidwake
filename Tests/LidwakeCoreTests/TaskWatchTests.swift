import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct TaskWatchTests {
    private enum Call: Equatable {
      case find
      case holds(TaskHolder)
    }

    private final class Scanner: HolderScanner, @unchecked Sendable {
      private let lock = NSLock()
      private var holder: TaskHolder?
      private var calls: [Call] = []
      private var duringFind: (@Sendable () -> Void)?

      init(_ initial: TaskHolder? = nil) { self.holder = initial }
      var trace: [Call] { lock.withLock { calls } }

      func setTruth(_ holder: TaskHolder?) { lock.withLock { self.holder = holder } }
      func onNextFind(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { duringFind = action }
      }

      func holds(_ holder: TaskHolder) -> Bool {
        lock.withLock {
          calls.append(.holds(holder))
          return self.holder == holder
        }
      }

      func findHolder() -> TaskHolder? {
        let (holder, action) = lock.withLock {
          calls.append(.find)
          defer { duringFind = nil }
          return (holder, duringFind)
        }
        action?()
        return holder
      }
    }

    private let a = TaskHolder(pid: 27, startTime: 50, fd: 3)
    private let b = TaskHolder(pid: 27, startTime: 51, fd: 3)

    @Test func answersMatchChangingScannerTruthAfterEveryDirtyMark() {
      let scanner = Scanner()
      let watch = TaskWatch(scanner: scanner)
      for (step, holder) in [a, b, nil, nil, a, nil, b, b, nil].enumerated() {
        scanner.setTruth(holder)
        watch.markDirty()
        #expect(watch.hasOpenTaskOutput() == (holder != nil), "step \(step)")
        #expect(watch.hasOpenTaskOutput() == (holder != nil), "cached step \(step)")
      }
    }

    @Test func startsDirtyAndCachesANegativeUntilMarkedEvenIfAHolderAppears() {
      let scanner = Scanner()
      let watch = TaskWatch(scanner: scanner)
      #expect(!watch.hasOpenTaskOutput())
      #expect(!watch.hasOpenTaskOutput())
      scanner.setTruth(a)
      #expect(!watch.hasOpenTaskOutput())
      #expect(scanner.trace == [.find])
      watch.markDirty()
      watch.markDirty()
      #expect(watch.hasOpenTaskOutput())
      #expect(scanner.trace == [.find, .find])
    }

    @Test func rechecksTheWitnessAndScansInTheSameCallWhenItStopsHolding() {
      let scanner = Scanner(a)
      let watch = TaskWatch(scanner: scanner)
      #expect(watch.hasOpenTaskOutput())
      watch.markDirty()
      #expect(watch.hasOpenTaskOutput())
      #expect(scanner.trace == [.find, .holds(a)])

      scanner.setTruth(b)
      #expect(watch.hasOpenTaskOutput())
      #expect(scanner.trace == [.find, .holds(a), .holds(a), .find])
      #expect(watch.hasOpenTaskOutput())
      scanner.setTruth(nil)
      #expect(!watch.hasOpenTaskOutput())
      #expect(!watch.hasOpenTaskOutput())
      #expect(scanner.trace == [.find, .holds(a), .holds(a), .find, .holds(b), .holds(b), .find])
    }

    @Test func dirtyMarkDuringFindSurvivesItsNegativeResult() {
      let scanner = Scanner()
      let watch = TaskWatch(scanner: scanner)
      let marked = DispatchSemaphore(value: 0)
      let completedInsideFind = DispatchSemaphore(value: 0)
      let replacement = a
      scanner.onNextFind { [weak scanner, weak watch] in
        guard let scanner, let watch else { return }
        scanner.setTruth(replacement)
        DispatchQueue.global().async {
          watch.markDirty()
          marked.signal()
        }
        if marked.wait(timeout: .now() + 2) == .success { completedInsideFind.signal() }
      }
      #expect(!watch.hasOpenTaskOutput())
      #expect(completedInsideFind.wait(timeout: .now()) == .success)
      #expect(watch.hasOpenTaskOutput())
      #expect(scanner.trace == [.find, .find])
    }
  }
}
