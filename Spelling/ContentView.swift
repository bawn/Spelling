//
//  ContentView.swift
//  Spelling
//
//  Created by lingchen on 2025/9/7.
//

import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

// MARK: - ViewModel
final class TrainerViewModel: ObservableObject {
    @Published var words: [String] = []
    @Published var currentIndex: Int = 0
    @Published var userInput: String = ""
    @Published var feedback: String = ""
    @Published var correctCount: Int = 0
    @Published var autoNext: Bool = true
    @Published var showReveal: Bool = false
    @Published var isLoaded: Bool = false
    @Published var isShowingCorrect: Bool = false        // 正确时高亮单词
    @Published var secondsToNext: Int? = nil             // 倒计时（秒）
    @Published var isShowingWrong: Bool = false          // 错误时将输入标红
    private var pendingAdvance: DispatchWorkItem?        // 3 秒后自动切换的任务
    private var pendingClear: DispatchWorkItem?          // 1 秒后清空输入
    private let bookmarkKey = "WordListBookmarkData"     // 安全书签存储键

    private let synthesizer = AVSpeechSynthesizer()
    private var voice: AVSpeechSynthesisVoice? = AVSpeechSynthesisVoice(language: "en-GB")

    init() {
        // 只解析一次语音，避免每次 speak 都触发系统的 MobileAsset 查询与 XPC 解码日志
        if let gb = AVSpeechSynthesisVoice(language: "en-GB") {
            self.voice = gb
        } else {
            // Fallback 候选：尽量选择接近的英语口音
            let fallbacks = ["en-IE", "en-AU", "en-IN", "en-ZA", "en-CA", "en-US"]
            for code in fallbacks {
                if let v = AVSpeechSynthesisVoice(language: code) {
                    self.voice = v
                    break
                }
            }
        }
        if self.voice == nil {
            // 最后兜底：系统默认（可能是当前语言）
            self.voice = AVSpeechSynthesisVoice.speechVoices().first
        }
        if let v = self.voice {
            print("✅ Using TTS voice: \(v.identifier) [\(v.language)]")
            if v.language != "en-GB" {
                print("ℹ️ 未找到英式(en-GB)语音，已用 \(v.language) 代替。可在 系统设置 → 辅助功能 → 朗读内容 → 管理声音 下载 English (UK)。")
            }
        } else {
            print("⚠️ 未找到任何可用语音，系统将回退到默认朗读。")
        }
    }

    var progressText: String {
        guard !words.isEmpty else { return "0 / 0" }
        return "\(min(currentIndex + 1, words.count)) / \(words.count)"
    }

    var progressFraction: Double {
        guard !words.isEmpty else { return 0 }
        return Double(currentIndex + 1) / Double(words.count)
    }

    var currentWord: String {
        guard !words.isEmpty, currentIndex < words.count else { return "" }
        return words[currentIndex]
    }

    // MARK: - IO
    func openWordList() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [.plainText, .json]
        } else {
            panel.allowedFileTypes = ["txt", "json"]
        }
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url {
            saveBookmark(for: url)
            loadWords(from: url)
        }
    }

    func loadWords(from url: URL) {
        var needsStop = false
        if url.startAccessingSecurityScopedResource() { needsStop = true }
        defer { if needsStop { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            var loaded: [String] = []
            if url.pathExtension.lowercased() == "json" {
                if let arr = try? JSONDecoder().decode([String].self, from: data) {
                    loaded = arr
                } else if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let arr = dict["words"] as? [String] {
                    loaded = arr
                }
            }
            if loaded.isEmpty,
               let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) {
                loaded = parseWords(from: text)
            }
            applyLoadedWords(loaded)
        } catch {
            feedback = "⚠️ 无法读取文件：\(error.localizedDescription)"
        }
    }

    private func saveBookmark(for url: URL) {
        do {
            let data = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: bookmarkKey)
        } catch {
            print("⚠️ 保存书签失败：\(error.localizedDescription)")
        }
    }

    func loadDefaultListOrAsk() {
        // 1) 优先从已保存的安全书签还原
        if let data = UserDefaults.standard.data(forKey: bookmarkKey) {
            var isStale = false
            do {
                let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
                if isStale {
                    // 书签过期则重建
                    saveBookmark(for: url)
                }
                loadWords(from: url)
                return
            } catch {
                print("⚠️ 还原书签失败：\(error.localizedDescription)")
            }
        }

        // 2) 无书签时，尝试默认路径（可能因沙盒无权限而失败）
        let defaultURL = URL(fileURLWithPath: "/Users/bawn/Documents/notion_words.json")
        do {
            try Data(contentsOf: defaultURL) // 先探测可读性
            loadWords(from: defaultURL)
            return
        } catch {
            // 3) 弹出面板让用户授予一次权限，并保存书签以便下次自动读取
            #if canImport(AppKit)
            DispatchQueue.main.async {
                let panel = NSOpenPanel()
                panel.allowsMultipleSelection = false
                panel.canChooseFiles = true
                if #available(macOS 11.0, *) {
                    panel.allowedContentTypes = [.json, .plainText]
                } else {
                    panel.allowedFileTypes = ["json", "txt"]
                }
                panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
                panel.message = "请选择你的词表（例如 notion_words.json）"
                panel.prompt = "选择词表"
                if panel.runModal() == .OK, let url = panel.url {
                    self.saveBookmark(for: url)
                    self.loadWords(from: url)
                } else {
                    self.feedback = "⚠️ 需要选择词表文件才能开始练习。"
                }
            }
            #endif
        }
    }

    // 载入工程内置词表（Bundle 资源）
    func loadBundledWordList() {
        if let url = Bundle.main.url(forResource: "notion_words", withExtension: "json") {
            loadWords(from: url)
        } else if let url = Bundle.main.url(forResource: "notion_words", withExtension: "txt") {
            loadWords(from: url)
        } else {
            feedback = "⚠️ 未找到内置词表 notion_words.(json/txt)。请检查是否已加入 Target Membership。"
        }
    }

    private func applyLoadedWords(_ raw: [String]) {
        let cleaned = raw
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .removingDuplicates()
        guard !cleaned.isEmpty else {
            feedback = "⚠️ 文件中没有可用的单词。"
            return
        }
        words = cleaned
        currentIndex = 0
        correctCount = 0
        userInput = ""
        feedback = ""
        isLoaded = true
        cancelPendingAdvance()
        isShowingCorrect = false
        secondsToNext = nil
        cancelPendingClear()
        isShowingWrong = false
        speakCurrent()
    }

    private func parseWords(from text: String) -> [String] {
        // 支持每行一个，或以逗号/分号/空白分隔
        let seps = CharacterSet(charactersIn: ",;\n\t ")
        return text.components(separatedBy: seps)
    }

    // MARK: - TTS
    func speakCurrent() {
        guard !currentWord.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: currentWord)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
    }

    func speakAgain() { speakCurrent() }

    // 管理倒计时
    private func cancelPendingAdvance() {
        pendingAdvance?.cancel()
        pendingAdvance = nil
        secondsToNext = nil
    }

    private func cancelPendingClear() {
        pendingClear?.cancel()
        pendingClear = nil
    }

    private func scheduleClearAfterWrong(delay seconds: Int = 1) {
        cancelPendingClear()
        isShowingWrong = true
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.userInput = ""
            self.isShowingWrong = false
        }
        pendingClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: work)
    }

    private func scheduleAdvanceAfterCorrect(delay seconds: Int = 3) {
        cancelPendingAdvance()
        cancelPendingClear()
        isShowingWrong = false
        isShowingCorrect = true
        secondsToNext = seconds

        // 每秒更新倒计时显示
        for i in 1...seconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(i)) { [weak self] in
                guard let self = self, self.pendingAdvance != nil else { return }
                let remain = seconds - i
                self.secondsToNext = (remain > 0) ? remain : nil
            }
        }

        // 到点后自动切换
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.isShowingCorrect = false
            self.secondsToNext = nil
            self.next()
        }
        pendingAdvance = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: work)
    }

    // MARK: - Flow
    func submit() {
        guard !currentWord.isEmpty else { return }
        // Debug print: 用户输入 vs 标准答案
        print("输入: '\(userInput)'  答案: '\(currentWord)'  |  归一化: '\(normalize(userInput))' vs '\(normalize(currentWord))'")
        if normalize(userInput) == normalize(currentWord) {
            correctCount += 1
            feedback = "✅ 正确！"
            isShowingWrong = false
            userInput = ""
            scheduleAdvanceAfterCorrect(delay: 3)
        } else {
            feedback = "❌ 再试试…"
            NSSound.beep()
            scheduleClearAfterWrong(delay: 1)
        }
    }

    func next() {
        cancelPendingAdvance()
        cancelPendingClear()
        isShowingCorrect = false
        isShowingWrong = false
        secondsToNext = nil
        guard !words.isEmpty else { return }
        if currentIndex + 1 < words.count {
            currentIndex += 1
            userInput = ""
            feedback = ""
            speakCurrent()
        } else {
            feedback = "🎉 全部完成！正确 \(correctCount)/\(words.count)"
        }
    }

    func restart() {
        guard !words.isEmpty else { return }
        words.shuffle()
        currentIndex = 0
        correctCount = 0
        userInput = ""
        feedback = ""
        isLoaded = true
        cancelPendingAdvance()
        cancelPendingClear()
        isShowingCorrect = false
        isShowingWrong = false
        secondsToNext = nil
        speakCurrent()
    }

    func skip() { next() }
    func reveal() { showReveal.toggle() }

    // MARK: - Utils
    private func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

// MARK: - View
struct ContentView: View {
    @StateObject private var vm = TrainerViewModel()
    @FocusState private var isTyping: Bool
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if let s = vm.secondsToNext, vm.isShowingCorrect {
                    Text("\(s)s 后切换下一个")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(action: { vm.restart() }) {
                    Label("重新开始", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!vm.isLoaded)
            }
            Spacer()

            // Centered single input (no border)
            VStack(spacing: 16) {
                if vm.isShowingCorrect {
                    Text(vm.currentWord)
                        .font(.system(size: 50, weight: .semibold))
                        .foregroundColor(.green)
                        .padding(.vertical, 16)
                        .padding(.horizontal, 24)
                        .frame(maxWidth: 600)
                        .frame(minHeight: 168)
                        .background(Color(red: 238.0/255.0, green: 238.0/255.0, blue: 238.0/255.0, opacity: 1))     // 浅灰底色
                        .cornerRadius(12)
                        .frame(maxWidth: .infinity)
                } else {
                    TextField("输入你听到的单词…", text: $vm.userInput, onCommit: { vm.submit() })
                        .textFieldStyle(.plain)                // 无边框
                        .font(.system(size: 50, weight: .regular))
                        .foregroundColor(vm.isShowingWrong ? .red : .primary)
                        .multilineTextAlignment(.center)
                        .disabled(!vm.isLoaded)
                        .padding(.vertical, 16)
                        .padding(.horizontal, 24)
                        .frame(maxWidth: 600)
                        .frame(minHeight: 168)
                        .background(Color(red: 238.0/255.0, green: 238.0/255.0, blue: 238.0/255.0, opacity: 1))       // 浅灰底色
                        .cornerRadius(12)
                        .focused($isTyping)
                        .onAppear { isTyping = true }
                        .frame(maxWidth: .infinity)
                }
            }

            HStack(spacing: 12) {
                Text(vm.feedback)
                    .foregroundColor(vm.feedback.hasPrefix("✅") ? .green : (vm.feedback.hasPrefix("❌") ? .red : .secondary))

                if vm.showReveal {
                    Text("答案：\(vm.currentWord)")
                        .font(.title3).bold()
                        .foregroundColor(.primary)
                        .transition(.opacity)
                }
            }
            Spacer()
            HStack(spacing: 8) {
                ProgressView(value: vm.progressFraction)
                    .frame(maxWidth: .infinity)
                Text(vm.progressText)
                    .monospacedDigit()
            }
            .padding(.bottom, 12)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.white.ignoresSafeArea())   // 仅背景铺满，内容仍遵守安全区
        .onAppear {
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    if event.keyCode == 48 { // Tab 键
                        vm.speakAgain()
                        return nil // 吞掉事件，避免焦点跳转
                    }
                    return event
                }
            }
            if !vm.isLoaded {
                vm.loadBundledWordList()
            }
        }
        .onDisappear {
            if let m = keyMonitor {
                NSEvent.removeMonitor(m)
                keyMonitor = nil
            }
        }
    }
}

#Preview {
    ContentView()
}

// MARK: - Helpers
extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var seen: Set<Element> = []
        return filter { seen.insert($0).inserted }
    }
}
