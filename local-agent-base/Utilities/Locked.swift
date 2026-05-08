import Foundation

/// `NSLock` で 1 値を保護する汎用ラッパ。`@Sendable` に振る舞わせるために
/// `@unchecked Sendable` を採用し、全 mutation を内部 lock 経由に揃えること
/// で実質的な thread safety を担保する。
///
/// 同型の薄いラッパ (`ByteCounter`, `RawDataBuffer`, `SandboxProbeCache` など)
/// が複数できると、片方で lock 順序ミスや deadlock を入れたときに他がチェッ
/// クポイントにならない。1 つに集約することで `@unchecked Sendable` のレビュー
/// 対象を 1 箇所に絞る。
///
/// **`Value: Sendable` 制約**: lock 保護は「保持中の `storedValue` への並列
/// 同時アクセス」を排除するだけで、`value` getter が返すコピーが reference
/// type だとロック外で freely mutated されうる。`Sendable` 制約で「値型 or
/// `Sendable` 準拠 reference type」だけを許可し、unchecked Sendable の
/// 健全性を構造的に保つ。
///
/// `OSAllocatedUnfairLock<T>` も Swift 5.10+ で利用可能だが、当面は macOS 13 を
/// 基本サポートに残すために NSLock ベースで内製する。
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Value

    init(_ initial: Value) {
        storedValue = initial
    }

    /// 現在値を取得。`Value` が値型 / immutable reference 前提。
    var value: Value {
        lock.lock(); defer { lock.unlock() }
        return storedValue
    }

    /// 値を上書き。
    func set(_ newValue: Value) {
        lock.lock(); defer { lock.unlock() }
        storedValue = newValue
    }

    /// 現在値を読みつつ条件付きで更新する atomic transition。`bumpAndGet` 等の
    /// read-modify-write を 1 lock 取得で表現できるようにする。戻り値は
    /// 更新後の値。`transform` 内で throw した場合も lock は確実に解放される
    /// (`defer` 経由)。
    @discardableResult
    func mutate<Result>(_ transform: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock(); defer { lock.unlock() }
        return try transform(&storedValue)
    }
}
