/// Counts calls made from tasks.
actor CallCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}
