/// Nothing uses this. The end-to-end tests delete it while zapr is not running, to check that a
/// start without a build notices a file that is gone.
enum Leftover {
    static let value = 1
}
