/// Snapshot-based undo/redo, like `AnnotationDocument`: record the value
/// *before* each edit. Edit projects are small, so snapshots are cheap and
/// undo is trivially correct.
///
/// A step can carry a name ("Agent: Add Zoom", PRD AG-5) for the Undo
/// button; unnamed steps are the person's own edits.
public struct UndoHistory<Value> {
    fileprivate struct Step {
        var value: Value
        var name: String?
    }

    private var undoStack: [Step] = []
    private var redoStack: [Step] = []
    private let limit: Int

    public init(limit: Int = 200) {
        self.limit = max(1, limit)
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    /// The name of the step `undo` takes back, if it has one.
    public var undoName: String? { undoStack.last?.name }
    /// The name of the step `redo` makes again, if it has one.
    public var redoName: String? { redoStack.last?.name }

    /// Call before changing `value`; clears the redo stack.
    public mutating func record(_ value: Value, name: String? = nil) {
        undoStack.append(Step(value: value, name: name))
        if undoStack.count > limit { undoStack.removeFirst(undoStack.count - limit) }
        redoStack.removeAll()
    }

    /// The value to restore, or `nil` if there's nothing to undo.
    public mutating func undo(current: Value) -> Value? {
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(Step(value: current, name: previous.name))
        return previous.value
    }

    public mutating func redo(current: Value) -> Value? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(Step(value: current, name: next.name))
        return next.value
    }
}

extension UndoHistory: Sendable where Value: Sendable {}
extension UndoHistory.Step: Sendable where Value: Sendable {}
