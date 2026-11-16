import AppKit

/// 稳定的内部失败分类；不包含剪贴板内容或原始系统日志，展示文案由调用方本地化。
enum ClipboardWriteFailure: String, Error {
  case accessDenied
  case backupUnavailable
  case backupTooLarge
  case changed
  case writeRejected
  case restoreFailed
}

/// 剪贴板替换；先准备 PNG 与原始格式快照，失败时仅在无人接管的情况下恢复。
@MainActor
enum PasteboardWriter {
  /// 保留 Bool 接口供既有调用方使用；完整失败分类见 writeResult，测试写入器不操作系统通用剪贴板。
  static func write(
    _ data: Data, to pasteboard: NSPasteboard,
    writer: ((NSPasteboard, [NSPasteboardItem]) -> Bool)? = nil
  ) -> Bool {
    if case .success = writeResult(data, to: pasteboard, writer: writer) { return true }
    return false
  }

  /// 完整备份后写入 PNG，默认备份上限 64 MiB；容量参数用于隔离边界测试，不放宽生产限制。
  /// 系统不支持跨进程原子事务；读取失败、竞态和系统写入/恢复失败分别返回，截图由调用方保留。
  static func writeResult(
    _ data: Data, to pasteboard: NSPasteboard, maximumBackupBytes: Int = 64 * 1024 * 1024,
    writer: ((NSPasteboard, [NSPasteboardItem]) -> Bool)? = nil
  ) -> Result<Void, ClipboardWriteFailure> {
    let item = NSPasteboardItem()
    guard item.setData(data, forType: .png) else { return .failure(.writeRejected) }
    let originalCount = pasteboard.changeCount
    do {
      let previous = try PasteboardSnapshot.capture(pasteboard, maximumBytes: maximumBackupBytes)
      guard pasteboard.changeCount == originalCount else { return .failure(.changed) }
      let clearedCount = pasteboard.clearContents()
      let succeeded = writer?(pasteboard, [item]) ?? pasteboard.writeObjects([item])
      guard !succeeded else { return .success(()) }
      try previous.restore(to: pasteboard, unchangedSince: clearedCount)
      return .failure(.writeRejected)
    } catch let failure as ClipboardWriteFailure {
      return .failure(failure)
    } catch {
      return .failure(.backupUnavailable)
    }
  }
}
