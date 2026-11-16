import AppKit
import ApplicationServices
import FeatherCore
import Testing

@testable import Feather

/// 只使用独立剪贴板和生成内容，覆盖截图、系统转换与 WPS 旧格式的复制及失败恢复。
@MainActor
@Suite(.serialized)
struct PasteboardCompatibilityTests {
  private let legacyType = "com.trolltech.anymime.Kingsoft WPS 9.0 Format"
  private let emptyType = "com.trolltech.anymime.Kingsoft Data Descriptor"

  /// 非正方形截图触发系统提供但无法兑现的 PVR 转换；只写入实际 PNG/TIFF，不写转换结果。
  private func seedScreenshot(_ board: NSPasteboard) throws -> (png: Data, tiff: Data) {
    let context = try #require(
      CGContext(
        data: nil, width: 631, height: 389, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(gray: 0.5, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 631, height: 389))
    let bitmap = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    let tiff = try #require(bitmap.tiffRepresentation)
    let item = NSPasteboardItem()
    #expect(item.setData(png, forType: .png))
    #expect(item.setData(tiff, forType: .tiff))
    #expect(board.writeObjects([item]))
    return (png, tiff)
  }

  /// 旧内容是截图时仍可复制；备份上限只计算原数据，不触发或保存系统的衍生格式。
  @Test(arguments: [false, true])
  func copyingAfterScreenshotDoesNotRequireSystemImageConversions(limitToOriginalBytes: Bool) throws
  {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let original = try seedScreenshot(board)
    let before = board.changeCount
    let result = PasteboardWriter.writeResult(
      original.png, to: board,
      maximumBackupBytes: limitToOriginalBytes
        ? original.png.count + original.tiff.count : 64 * 1024 * 1024)
    if case .failure(let failure) = result {
      Issue.record("Copying after a screenshot failed: \(failure)")
    }
    #expect(board.data(forType: .png) == original.png)
    #expect(board.changeCount != before)
  }

  /// 写入失败恢复原截图字节，不把系统转换出来的图像格式固化进剪贴板。
  @Test func failedWriteRestoresOriginalScreenshotRepresentations() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let original = try seedScreenshot(board)
    var writerCalls = 0
    let result = PasteboardWriter.writeResult(original.png, to: board) { _, _ in
      writerCalls += 1
      return false
    }
    guard case .failure(let failure) = result else {
      Issue.record("An injected write failure must be reported")
      return
    }
    #expect(failure == .writeRejected)
    #expect(writerCalls == 1)
    #expect(board.data(forType: .png) == original.png)
    #expect(board.data(forType: .tiff) == original.tiff)
    var created: Pasteboard?
    #expect(PasteboardCreate(board.name.rawValue as CFString, &created) == noErr)
    let reference = try #require(created)
    _ = PasteboardSynchronize(reference)
    var identifier: PasteboardItemID?
    #expect(PasteboardGetItemIdentifier(reference, 1, &identifier) == noErr)
    var flags = PasteboardFlavorFlags(rawValue: 0)
    #expect(
      PasteboardGetItemFlavorFlags(
        reference, try #require(identifier), "public.jpeg" as CFString, &flags) == noErr)
    #expect(flags.contains(.systemTranslated))
  }

  /// 发送方标记的转换数据仍是原内容，不能与系统生成的衍生格式一起忽略。
  @Test func senderTranslatedPayloadAndFlagsSurviveFailedWrite() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    var created: Pasteboard?
    #expect(PasteboardCreate(board.name.rawValue as CFString, &created) == noErr)
    let reference = try #require(created)
    #expect(PasteboardClear(reference) == noErr)
    let identifier = try #require(PasteboardItemID(bitPattern: 1))
    let type = "org.feather.tests.sender-translated" as CFString
    let payload = Data([1, 2, 3])
    let originalFlags: PasteboardFlavorFlags = [.senderTranslated, .notSaved]
    #expect(
      PasteboardPutItemFlavor(reference, identifier, type, payload as CFData, originalFlags)
        == noErr)
    let result = PasteboardWriter.writeResult(Data([9]), to: board) { _, _ in false }
    guard case .failure(let failure) = result else {
      Issue.record("An injected write failure must be reported")
      return
    }
    #expect(failure == .writeRejected)
    _ = PasteboardSynchronize(reference)
    var restored: CFData?
    var flags = PasteboardFlavorFlags(rawValue: 0)
    #expect(PasteboardCopyItemFlavorData(reference, identifier, type, &restored) == noErr)
    #expect((try #require(restored)) as Data == payload)
    #expect(PasteboardGetItemFlavorFlags(reference, identifier, type, &flags) == noErr)
    #expect(flags == originalFlags)
  }

  /// 使用系统原始接口创建带空格的旧格式，复现 WPS 与 AppKit UTI 校验之间的差异。
  private func seed(_ board: NSPasteboard) throws -> Pasteboard {
    var created: Pasteboard?
    #expect(PasteboardCreate(board.name.rawValue as CFString, &created) == noErr)
    let reference = try #require(created)
    #expect(PasteboardClear(reference) == noErr)
    let first = try #require(PasteboardItemID(bitPattern: 1))
    let second = try #require(PasteboardItemID(bitPattern: 2))
    for (identifier, type, data) in [
      (first, legacyType, Data([1, 2, 3])),
      (first, emptyType, Data()),
      (first, NSPasteboard.PasteboardType.string.rawValue, Data("first".utf8)),
      (second, NSPasteboard.PasteboardType.string.rawValue, Data("second".utf8)),
    ] {
      #expect(
        PasteboardPutItemFlavor(
          reference, identifier, type as CFString, data as CFData, .init(rawValue: 0)) == noErr)
    }
    return reference
  }

  /// 已有 WPS 数据时，从编辑文档复制真实 PNG 并完成；不以丢弃旧格式绕过备份。
  @Test func copyingAfterWPSContentCompletesWithoutClipboardError() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    _ = try seed(board)
    let suite = "FeatherLegacyClipboard.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let context = try #require(
      CGContext(
        data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let document = EditorDocument(
      image: try #require(context.makeImage()), appModel: AppModel(defaults: defaults),
      pasteboard: board)
    var closed = 0
    document.onClose = { closed += 1 }
    document.copy(closeAfter: true)
    await document.exportTask?.value
    #expect(document.error == nil)
    #expect(closed == 1)
    let png = try #require(board.data(forType: .png))
    #expect(NSBitmapImageRep(data: png)?.pixelsWide == 16)
  }

  /// 故意拒绝新 PNG 后，必须按原项目顺序恢复私有二进制、零字节格式和第二条文字。
  @Test func failedWriteRestoresLegacyPayloadsAndEmptyFormats() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let reference = try seed(board)
    var writerCalls = 0
    #expect(
      !PasteboardWriter.write(
        Data([9]), to: board,
        writer: { _, _ in
          writerCalls += 1
          return false
        }))
    #expect(writerCalls == 1)
    _ = PasteboardSynchronize(reference)
    for (index, type, expected) in [
      (1, legacyType, Data([1, 2, 3])),
      (1, emptyType, Data()),
      (2, NSPasteboard.PasteboardType.string.rawValue, Data("second".utf8)),
    ] {
      var identifier: PasteboardItemID?
      #expect(PasteboardGetItemIdentifier(reference, index, &identifier) == noErr)
      var data: CFData?
      #expect(
        PasteboardCopyItemFlavorData(
          reference, try #require(identifier), type as CFString, &data) == noErr)
      #expect((try #require(data)) as Data == expected)
    }
  }

  /// 备份超限不调用写入器、不改变剪贴板；与系统写入拒绝分开反馈。
  @Test func oversizedBackupPreservesOriginalWithoutWriting() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setData(Data(repeating: 7, count: 32), forType: .png)
    let before = board.changeCount
    var writerCalls = 0
    let result = PasteboardWriter.writeResult(
      Data([9]), to: board, maximumBackupBytes: 16,
      writer: { _, _ in
        writerCalls += 1
        return true
      })
    guard case .failure(let failure) = result else {
      Issue.record("An oversized backup must fail before writing")
      return
    }
    #expect(failure == .backupTooLarge && writerCalls == 0)
    #expect(board.changeCount == before)
    #expect(board.data(forType: .png) == Data(repeating: 7, count: 32))
    #expect(EditorDocument.message(for: failure) == L.text("copy.backupTooLarge"))
  }

  /// 未兑现且无法读取的格式仍须保留，不能把兼容旧格式误实现成丢弃读取失败的数据。
  @Test func unavailablePayloadIsNotSilentlyDiscarded() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.declareTypes(
      [.string, NSPasteboard.PasteboardType("org.feather.tests.unavailable")], owner: nil)
    board.setString("preserved", forType: .string)
    let before = board.changeCount
    let result = PasteboardWriter.writeResult(Data([9]), to: board)
    guard case .failure(let failure) = result else {
      Issue.record("Unavailable clipboard data must not be discarded")
      return
    }
    #expect(failure == .backupUnavailable)
    #expect(board.changeCount == before && board.string(forType: .string) == "preserved")
  }

  /// 在新写入失败前有其他写入者接管，不能用旧快照覆盖刚复制的内容。
  @Test func concurrentClipboardUpdateGetsSpecificFailure() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("old", forType: .string)
    let result = PasteboardWriter.writeResult(Data([9]), to: board) { board, _ in
      board.clearContents()
      board.setString("new external value", forType: .string)
      return false
    }
    guard case .failure(let failure) = result else {
      Issue.record("Concurrent replacement must be reported")
      return
    }
    #expect(failure == .changed)
    #expect(board.string(forType: .string) == "new external value")
    #expect(EditorDocument.message(for: failure) == L.text("copy.changed"))
  }

  /// 保存后的复制失败不能隐藏已落盘事实，也不能关闭仍可重试的编辑会话。
  @Test func savedFileSurvivesClipboardBackupFailure() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.declareTypes([NSPasteboard.PasteboardType("org.feather.tests.unavailable")], owner: nil)
    let suite = "FeatherSaveClipboard.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(defaults: defaults)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    model.saveDirectory = directory
    model.copyAfterSave = true
    let context = try #require(
      CGContext(
        data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let document = EditorDocument(
      image: try #require(context.makeImage()), appModel: model, pasteboard: board)
    var closed = false
    document.onClose = { closed = true }
    document.save(closeAfter: true)
    await document.exportTask?.value
    let saved = try #require(document.savedURL)
    #expect(NSBitmapImageRep(data: try Data(contentsOf: saved))?.pixelsWide == 16)
    #expect(!closed && !document.isExporting)
    #expect(
      document.error == L.format("copy.failedAfterSaveReason", L.text("copy.backupUnavailable")))
  }
}
