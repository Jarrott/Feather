import AppKit
import ApplicationServices

/// 原始格式快照，兼容 WPS/Qt 非 UTI 格式名；仅在 MainActor 调用系统接口，内容不落盘。
@MainActor
struct PasteboardSnapshot {
  private struct Flavor {
    let type: String
    let data: Data
    let flags: PasteboardFlavorFlags
  }

  private struct Item {
    let identifier: PasteboardItemID
    let flavors: [Flavor]
  }

  private let reference: Pasteboard
  private let items: [Item]

  /// 完整读取可见项目的原始格式，包含零字节载荷；原数据读取失败或超限均在清空前抛出。
  /// 系统衍生格式由原数据按需转换，不读取、不计入额度；发送方的 translated/promised 格式仍须备份。
  /// 使用原始格式接口避免 AppKit 的 UTI 名称校验；明确拒绝访问时不尝试兼容读取。
  static func capture(_ board: NSPasteboard, maximumBytes: Int) throws -> PasteboardSnapshot {
    guard maximumBytes >= 0 else { throw ClipboardWriteFailure.backupTooLarge }
    if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny {
      throw ClipboardWriteFailure.accessDenied
    }
    var created: Pasteboard?
    guard PasteboardCreate(board.name.rawValue as CFString, &created) == noErr,
      let reference = created
    else { throw ClipboardWriteFailure.backupUnavailable }
    _ = PasteboardSynchronize(reference)
    var count = 0
    guard PasteboardGetItemCount(reference, &count) == noErr, count >= 0 else {
      throw ClipboardWriteFailure.backupUnavailable
    }
    var items: [Item] = []
    var remainingBytes = maximumBytes
    for index in 0..<count {
      var identifier: PasteboardItemID?
      guard PasteboardGetItemIdentifier(reference, index + 1, &identifier) == noErr,
        let identifier
      else { throw ClipboardWriteFailure.backupUnavailable }
      var available: CFArray?
      guard PasteboardCopyItemFlavors(reference, identifier, &available) == noErr,
        let types = available as? [String], !types.isEmpty
      else { throw ClipboardWriteFailure.backupUnavailable }
      var flavors: [Flavor] = []
      for type in types {
        var flags = PasteboardFlavorFlags(rawValue: 0)
        guard
          PasteboardGetItemFlavorFlags(reference, identifier, type as CFString, &flags) == noErr
        else { throw ClipboardWriteFailure.backupUnavailable }
        // 系统会列出无法实际转换的格式（例如非正方形截图的 PVR），它们不是待恢复的原数据。
        if flags.contains(.systemTranslated) { continue }
        var payload: CFData?
        guard
          PasteboardCopyItemFlavorData(reference, identifier, type as CFString, &payload) == noErr,
          let payload
        else { throw ClipboardWriteFailure.backupUnavailable }
        let size = CFDataGetLength(payload)
        guard size <= remainingBytes else { throw ClipboardWriteFailure.backupTooLarge }
        remainingBytes -= size
        // 系统生成的 translated/promised 标记不能回写；数据已兑现，只保留客户端可设置的标记。
        let writableFlags = flags.intersection([
          .senderOnly, .senderTranslated, .notSaved, .requestOnly,
        ])
        flavors.append(Flavor(type: type, data: payload as Data, flags: writableFlags))
      }
      guard !flavors.isEmpty else { throw ClipboardWriteFailure.backupUnavailable }
      items.append(Item(identifier: identifier, flavors: flavors))
    }
    return PasteboardSnapshot(reference: reference, items: items)
  }

  /// 新写入失败且无人接管时按原顺序恢复；恢复期间失去所有权即停止，不覆盖其他应用。
  /// 系统不提供跨进程事务；任何恢复失败明确上报，绝不宣称原内容已完整恢复。
  func restore(to board: NSPasteboard, unchangedSince changeCount: Int) throws {
    guard board.changeCount == changeCount else { throw ClipboardWriteFailure.changed }
    guard PasteboardClear(reference) == noErr else { throw ClipboardWriteFailure.restoreFailed }
    for item in items {
      for flavor in item.flavors {
        guard PasteboardSynchronize(reference).contains(.clientIsOwner) else {
          throw ClipboardWriteFailure.changed
        }
        guard
          PasteboardPutItemFlavor(
            reference, item.identifier, flavor.type as CFString, flavor.data as CFData,
            flavor.flags) == noErr
        else { throw ClipboardWriteFailure.restoreFailed }
      }
    }
  }
}
