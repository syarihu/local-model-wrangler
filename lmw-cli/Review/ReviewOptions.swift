/// The command line of `lmw review`.
struct ReviewOptions: Equatable {
    var base: String?
    var uncommitted = false
    var format: OutputFormat = .pretty
    var timeoutSeconds: Int?
    var waitTimeoutSeconds = 300
    var trust = false
    var startServer = false

    /// A longer timeout is cut to this: huge numbers can overflow the clock.
    static let maxTimeoutSeconds = 365 * 24 * 60 * 60

    enum Parsed: Equatable {
        case run(ReviewOptions)
        case help
        case usageError(String)
    }

    static let usage = """
    usage: lmw review [base] [--uncommitted] [--format pretty|plain|json]
                      [--wait-timeout SECS] [--timeout SECS] [--trust] [--start-server]

    Reviews base...HEAD with the local model, in explore mode. Without base it is the
    default branch (origin/HEAD, else origin/main, origin/master, main or master).
    Only committed changes are reviewed unless --uncommitted is given.

    --uncommitted        Reviews staged, unstaged and untracked changes instead.
    --format FORMAT      plain prints one finding per line, json a single object.
    --wait-timeout SECS  How long to wait for another turn in the app (default: 300).
    --timeout SECS       Cancels the review if it runs longer than SECS.
    --trust              Trusts the current folder without asking.
    --start-server       Has the app start the LLM server without asking.

    At a terminal with the pretty format, the chat stays open after the review.
    Exit status of a run that prints and exits: 0 the review completed (with or
    without findings) or there was nothing to review, 1 it did not complete, 2 usage
    error. When the chat stays open, the exit status is the chat's.
    """

    static func parse(_ arguments: [String]) -> Parsed {
        var options = ReviewOptions()
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--help", "-h":
                return .help
            case "--uncommitted":
                options.uncommitted = true
            case "--trust":
                options.trust = true
            case "--start-server":
                options.startServer = true
            case "--format":
                guard let format = iterator.next().flatMap(OutputFormat.init(rawValue:)) else {
                    return .usageError("--format requires a value (pretty|plain|json)")
                }
                options.format = format
            case "--timeout":
                guard let seconds = iterator.next().flatMap({ Int($0) }), seconds > 0 else {
                    return .usageError("--timeout requires a positive number of seconds")
                }
                options.timeoutSeconds = min(seconds, maxTimeoutSeconds)
            case "--wait-timeout":
                guard let seconds = iterator.next().flatMap({ Int($0) }), seconds >= 0 else {
                    return .usageError("--wait-timeout requires a non-negative number of seconds")
                }
                options.waitTimeoutSeconds = seconds
            default:
                if argument.hasPrefix("-") {
                    return .usageError("Unknown option: \(argument) (lmw review --help for usage)")
                }
                guard options.base == nil, !argument.isEmpty else {
                    return .usageError("lmw review takes one base (lmw review --help for usage)")
                }
                options.base = argument
            }
        }
        if options.uncommitted, options.base != nil {
            return .usageError("--uncommitted cannot be used with a base")
        }
        return .run(options)
    }
}
