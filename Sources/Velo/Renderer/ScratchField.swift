import Foundation

/// A fixed-size numeric field with no bounds checking.
///
/// For the inner loops of the simulated scenes, and nothing else. A `[Float]`
/// carries a bounds check on every access, and in a loop that touches millions
/// of elements a second that check is not noise — profiling the flock showed
/// roughly a quarter of its time inside compiler-generated bounds and
/// exclusivity checks rather than inside the arithmetic they guard.
///
/// The trade is deliberate and narrow. These fields are allocated once at a
/// size fixed at compile time, indexed only by loops whose bounds are derived
/// from that same size, and never handed to anything outside their scene. That
/// is the case where the check can be shown to be unnecessary rather than
/// merely hoped to be — anywhere else, use an array.
struct ScratchField<Element: Numeric> {
    let base: UnsafeMutablePointer<Element>
    let count: Int

    init(_ count: Int, filled value: Element = .zero) {
        self.count = count
        base = .allocate(capacity: count)
        base.initialize(repeating: value, count: count)
    }

    subscript(i: Int) -> Element {
        get { base[i] }
        nonmutating set { base[i] = newValue }
    }

    /// Scenes live for the lifetime of the renderer, so this is called from
    /// their `deinit` rather than being managed automatically — a struct cannot
    /// have one, and making this a class to get it would put a reference count
    /// back into the loop this exists to speed up.
    func deallocate() {
        base.deinitialize(count: count)
        base.deallocate()
    }

    func fill(_ value: Element) {
        base.update(repeating: value, count: count)
    }
}
