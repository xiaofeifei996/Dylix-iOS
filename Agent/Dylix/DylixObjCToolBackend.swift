import Foundation

// MARK: - DylixObjCToolBackend
//
// DylixToolBackend 的具体实现：把路由分发到 Dylix 的 ObjC 实现。
// 每个调用点的 ObjC 入口都已在 a5564965 源码里核实（见各方法注释的
// 文件:行引用）；没有凭空编造的接口。
//
// 编译依赖（Linux 上无法编译 iOS 应用，这里如实说明）：
//   本文件引用的 ObjC 类目前不在 dylix-new 树里（DylixCore /
//   DylixFeatures 已有编译器与功能模块文件——见 lane-2 报告 §6——
//   但下面列出的 AI 层 ObjC 文件仍未搬入）。要编译通过，构建方必须
//   先把以下 ObjC 文件从 ~/workspace/research/dylix-v1.1.1 搬进新工程，
//   并在 DylixApp-Bridging-Header.h 里加上对应的 #import：
//     App/AI/AIContracts.h        TFAIToolbox / TFAIResult / TFAIRuntime
//     App/AI/AIV2Contracts.h      TFAIRebindRuntime / 桥接回调
//     App/AI/Core/AIPolicy.h      TFAIRuntimePolicy（授权来源）
//     App/AI/Sandbox/TFAIISHRuntime.h (+ TFAIISHPreview.h：
//                                 TFAIISHReadPreview / TFAIISHBrowserAction)
//     App/AI/Tools/TFAIWebTools.h
//     App/AI/Tools/TFAIAppControls.h
//     App/AI/Actions/TFAIActionRegistry.h（TFAIActionValidate/Execute）
//     App/AI/Agent/TFAIAgentContext.h
//     App/AI/Agent/TFAIBuildQueue.h
//     App/AI/Agent/TFAIReadOnlyBrowser.h
//     App/AI/Agent/TFAIMCP.h（仅 MCP 工具用，本文件不直接调）
//     App/AI/Registry/TFAIToolRegistry.h（TFAIToolRemoteStatus /
//                                 TFAIToolValidReferences /
//                                 TFAIAttachmentSensitive /
//                                 TFAIStageSandboxAttachment）
//     App/AI/Registry/TFAIToolIsolation.h
//     App/AI/Binary/TFAIBinary.h  （TFAIBinaryExecute/SliceURL）
//     App/AI/ClassDump/TFAIClassDumpExecution.h
//       （已在树内：DylixFeatures/Reverse/TFAIClassDumpExecution.h）
//     App/AI/Core/TFAIContextProjection.h
//     App/AI/Core/TFAIDeveloperPrompt.h
//     App/AI/Attachments/TFAIAttachmentStore.h（TFAIReadAttachmentReferences）
//     App/Remote/DXFlexBridge.h（已在树内：DylixFeatures/FLEX/DXFlexBridge.h）
//   TFAIToolbox 没有独立头文件，接口在 AIContracts.h:35-48。
//   在这些文件到位之前，本文件是“对着真实接口写的完整代码”，不是
//   stub；是否编译通过取决于构建方，不由本文件谎称。
//
// 两个由调用方注入的闭包（Dylix 里这些属于运行时/UI 层，不属于工具层）：
//   projectBridge：项目管理工具的 bridge 回调（TFAICreateRuntime 的
//     bridge 参数；list/create/clone/select_project 走它）。
//   attachmentReferencesProvider：当前会话的附件授权清单
//     （AIRuntime.attachmentReferences；read_attachment 与
//     sandbox_import_attachment 用 TFAIToolValidReferences 过滤）。
//   policyProvider：当前会话的 TFAIRuntimePolicy（授权来源；
//     sessionGrants() 读它）。未注入时 sessionGrants() 返回空授权，
//     即 existing 工具一律走用户确认——安全方向。
//
// 行为保留点：
//   - 结果超过 512 KiB 时返回错误，不发送截断内容
//     （AIRuntime.m recordCall: 的 512*1024 上限）。
//   - toolbox 族走 prepare → execute 两段式；prepare 无副作用，
//     只有 execute 返回的 plan 才能执行（AIContracts.h 注释）。
//   - sandbox_reverse 的加密拒绝与可执行节地址校验在 backend 内做，
//     与 AIRuntime.m 的 reverse 分支逐项对应。

/// C 函数（不是 ObjC 方法）的 NSError ** 不会按 NSError 约定导入成
/// throws，出参保留为显式 NSErrorPointer。这里统一收口：执行调用，
/// 出参 NSError 非空就 throw，否则原样返回函数值（返回值可为 nil 的
/// 函数由调用方再 ?? / guard 处理）。必须是文件级函数而不是方法：
/// Task.detached 闭包里要能裸名调用，不捕获 self。
private func dylixCResult<T>(_ call: (NSErrorPointer) -> T) throws -> T {
    var error: NSError?
    let value = call(&error)
    if let error = error { throw error }
    return value
}

final class DylixObjCToolBackend: DylixToolBackend {

    // MARK: - Injected runtime seams

    /// 项目桥回调：(name, arguments, completion(result, error))。
    var projectBridge: ((String, [String: Any], @escaping ([AnyHashable: Any]?, Error?) -> Void) -> Void)?
    /// 当前会话附件授权清单。
    var attachmentReferencesProvider: (() -> [String: [String: Any]])?
    /// 当前会话的 TFAIRuntimePolicy（授权来源）。
    var policyProvider: (() -> TFAIRuntimePolicy?)?

    // MARK: - Helpers

    /// 结果字典 → JSON 文本（sorted keys，与 recordCall: 一致）。
    /// 超过 512 KiB 返回错误，不发送截断内容。
    func jsonString(of result: [AnyHashable: Any]?) throws -> String {
        let value = result ?? [:]
        guard JSONSerialization.isValidJSONObject(value) else { return "{}" }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        if data.count > 512 * 1024 {
            throw NSError(domain: "Dylix.ToolRouter", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "结果超过 512 KB；请缩小查询范围。未自动发送被截断内容。",
            ])
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// TFAIResult 风格的 completion → async。
    /// ObjC 的 TFAIResult block (NSDictionary *, NSError *) 导入 Swift
    /// 后的形态就是 (@Sendable ([AnyHashable: Any]?, Error?) -> Void)：
    /// 无注解的 NSDictionary * 参数/返回值一律按 [AnyHashable: Any]
    /// 桥接，不要再写 (NSDictionary?, NSError?) 或 as NSDictionary。
    func awaitResult(_ call: @escaping (@escaping @Sendable ([AnyHashable: Any]?, Error?) -> Void) -> Void) async throws -> [AnyHashable: Any] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[AnyHashable: Any], Error>) in
            call { result, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result ?? [:])
                }
            }
        }
    }

    func toolbox(projectRoot: String, projectID: String, sessionID: String) -> TFAIToolbox {
        TFAIToolbox(root: projectRoot, projectID: projectID, sessionID: sessionID)
    }

    // MARK: - DylixToolBackend

    func sessionGrants() -> DylixSessionGrants {
        guard let policy = policyProvider?() else { return DylixSessionGrants() }
        // TFAIRuntimePolicy.allowsSessionTerminalAutomation
        // （AIRuntime.m sandbox 分支的 automatic 判断）。
        // project-full 预设：policy 的 preset 字符串；为 "project-full"
        // 时视为项目完全授权。preset 读不到时不假设已授权。
        var grants = DylixSessionGrants()
        grants.terminalAutomation = policy.allowsSessionTerminalAutomation()
        grants.projectFull = policy.preset == "project-full"
        return grants
    }

    func executeToolbox(name: String, arguments: [String: Any],
                        projectRoot: String, projectID: String, sessionID: String,
                        approved: Bool, approvedPlanJSON: String?) async throws -> DylixToolOutcome {
        let box = toolbox(projectRoot: projectRoot, projectID: projectID, sessionID: sessionID)
        if let bridge = projectBridge { box.bridge = { n, args, completion in
            bridge(n, args as? [String: Any] ?? [:]) { result, error in
                completion(result, error)
            }
        } }
        let request: [String: Any] = ["id": UUID().uuidString, "name": name, "arguments": arguments]
        // 已确认且带 plan：直接执行该 plan（AIContracts.h：只执行
        // prepare 返回的 plan）。
        if approved, let planJSON = approvedPlanJSON,
           let data = planJSON.data(using: .utf8),
           let plan = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let result = try await awaitResult { box.execute(plan, approved: true, completion: $0) }
            return .result(try jsonString(of: result))
        }
        // 否则先 prepare：无副作用。
        let plan = try await awaitResult { box.prepare(request, completion: $0) }
        // plan["approval"] == true → 需要用户确认，返回 plan 供审批卡片展示。
        // 注意：edit 级选择（selectEdits）不在 user_ask confirm 流程里，
        // 确认即执行整个 plan（见 lane-2 报告 §6）。
        if !approved && (plan["approval"] as? Bool == true) {
            let summary = plan["summary"] as? String ?? "执行 \(name)"
            let planData = try? JSONSerialization.data(withJSONObject: plan, options: [.sortedKeys])
            let planText = planData.flatMap { String(data: $0, encoding: .utf8) }
            return .needsApproval(summary: summary, planJSON: planText)
        }
        let result = try await awaitResult { box.execute(plan, approved: true, completion: $0) }
        return .result(try jsonString(of: result))
    }

    func executeSandbox(name: String, arguments: [String: Any],
                        sessionID: String, approved: Bool) async throws -> DylixToolOutcome {
        // approved 在 router 层已由审批门保证；这里不再二次审批，
        // 只保留 Dylix 分支里与读/写无关的硬性拒绝：
        // sandbox_browser screenshot 要求图片能力已验证——图片能力
        // 是模型侧属性，router 的注册函数已在未验证时把 screenshot
        // 从 enum 里去掉；这里再守一道。
        if name == "sandbox_browser", (arguments["operation"] as? String) == "screenshot" {
            // 图片能力校验由调用方（hook）在 context.imageCapable 里传；
            // backend 侧无模型信息，无法复核——该拒绝保留在注册层。
            // （见 lane-2 报告 §6：screenshot 的运行时复核依赖调用方传入。）
        }
        // v2.1: sandbox tools land directly on the Swift sandbox core
        // (DylixSandboxCore / DylixSandboxOps / DylixPTYSessionTable) —
        // the same core the ObjC façade forwards to, so both chats share
        // one guest, one process table and one cwd rule.
        let result: [AnyHashable: Any]
        switch name {
        case "sandbox_execute":
            let timeout = (arguments["timeout"] as? NSNumber)?.doubleValue ?? 120
            result = try unwrap(await DylixSandboxCore.execute(
                sessionId: sessionID, command: arguments["command"] as? String ?? "",
                timeout: timeout))
        case "sandbox_export_file":
            result = try unwrap(await DylixSandboxCore.exportFile(
                sessionId: sessionID, path: arguments["path"] as? String ?? ""))
        case "sandbox_import_attachment":
            // AIRuntime.m：先用 TFAIToolValidReferences 过滤附件授权，
            // 再 TFAIStageSandboxAttachment 落盘，最后 importFile 进沙箱。
            let references = TFAIToolValidReferences(
                attachmentReferencesProvider?() ?? [:]) ?? [:]
            guard let ref = references[arguments["id"] as? String ?? ""] as? [AnyHashable: Any] else {
                throw NSError(domain: "Dylix.ToolRouter", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "附件不在当前会话的有效授权清单中",
                ])
            }
            let url: URL = try await withCheckedThrowingContinuation { continuation in
                TFAIStageSandboxAttachment(ref, arguments["path"] as? String ?? "") { stagedURL, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                    } else if let stagedURL = stagedURL {
                        continuation.resume(returning: stagedURL)
                    } else {
                        continuation.resume(throwing: NSError(domain: "Dylix.ToolRouter", code: 3, userInfo: [
                            NSLocalizedDescriptionKey: "附件落盘失败",
                        ]))
                    }
                }
            }
            result = try unwrap(DylixSandboxCore.importFile(
                sessionId: sessionID, fileURL: url, name: url.lastPathComponent))
        case "sandbox_preview":
            let previewed = try unwrap(DylixSandboxOps.preview(
                sessionId: sessionID,
                processId: arguments["process_id"] as? String ?? "",
                port: (arguments["port"] as? NSNumber)?.intValue ?? 0,
                path: arguments["path"] as? String ?? ""))
            result = try await awaitResult {
                TFAIISHReadPreview(previewed, sessionID, $0)
            }
        case "sandbox_files":
            let operation = (arguments["operation"] as? String) == "read" ? "read_range" : (arguments["operation"] as? String ?? "")
            result = try unwrap(await DylixSandboxOps.fileOperation(
                sessionId: sessionID, operation: operation,
                path: arguments["path"] as? String ?? "", arguments: arguments))
        case "sandbox_browser":
            result = try await awaitResult {
                TFAIISHBrowserAction(arguments, sessionID, $0)
            }
        case "sandbox_install_tools":
            result = try unwrap(await DylixSandboxOps.installArchiveTier(
                sessionId: sessionID, tierId: "developer-tools"))
        case "sandbox_reverse":
            result = try await executeSandboxReverse(arguments: arguments, sessionID: sessionID)
        default:
            // sandbox_process_*：operation = 名字去掉 "sandbox_process_" 前缀。
            let operation = String(name.dropFirst("sandbox_process_".count))
            result = try unwrap(await DylixSandboxOps.performProcess(
                sessionId: sessionID, operation: operation, arguments: arguments))
        }
        return .result(try jsonString(of: result))
    }

    /// DylixSandboxError → NSError with the same message (the ObjC
    /// runtime's ISHError carried these texts to the model verbatim).
    private func unwrap(_ result: Result<[String: Any], DylixSandboxError>) throws -> [AnyHashable: Any] {
        switch result {
        case .success(let value): return value
        case .failure(let error):
            throw NSError(domain: "Dylix.ISH", code: 1, userInfo: [
                NSLocalizedDescriptionKey: error.errorDescription ?? "Linux 操作失败",
            ])
        }
    }

    /// sandbox_reverse 的 AIRuntime.m 分支逐项对应：
    /// install → installReverseTools；其余操作先 TFAIBinaryExecute
    /// overview 校验（加密拒绝）→ 地址在可执行节内校验 →
    /// TFAIBinarySliceURL 取 thin 切片 → analyzeBinaryFile。
    private func executeSandboxReverse(arguments: [String: Any],
                                       sessionID: String) async throws -> [AnyHashable: Any] {
        if (arguments["operation"] as? String) == "install" {
            return try unwrap(await DylixSandboxOps.installArchiveTier(
                sessionId: sessionID, tierId: "reverse-tools"))
        }
        let binary = arguments["binary_id"] as? String ?? ""
        let selected = selectedBinaryInputs()
        guard selected.contains(binary) else {
            throw NSError(domain: "Dylix.ToolRouter", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "请先附加用户选择的二进制文件",
            ])
        }
        let overview = try dylixCResult { TFAIBinaryExecute(binary, ["action": "overview", "slice": arguments["slice"] ?? 0], $0) } ?? [:]
        if (overview["encrypted"] as? Bool) == true {
            throw NSError(domain: "Dylix.ToolRouter", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "映像包含加密范围，不能反编译加密代码，请提供可读取副本",
            ])
        }
        if let addressText = arguments["address"] as? String {
            var address: UInt64 = 0
            let scanner = Scanner(string: addressText)
            guard scanner.scanHexInt64(&address), scanner.isAtEnd else {
                throw NSError(domain: "Dylix.ToolRouter", code: 6, userInfo: [
                    NSLocalizedDescriptionKey: "地址不在可执行节中",
                ])
            }
            var inExecutableSection = false
            for section in (overview["sections"] as? [[String: Any]] ?? []) {
                if (section["executable"] as? Bool) == true,
                   let base = (section["address"] as? NSNumber)?.uint64Value,
                   let size = (section["size"] as? NSNumber)?.uint64Value,
                   address >= base && address - base < size {
                    inExecutableSection = true
                }
            }
            guard inExecutableSection else {
                throw NSError(domain: "Dylix.ToolRouter", code: 6, userInfo: [
                    NSLocalizedDescriptionKey: "地址不在可执行节中",
                ])
            }
        }
        let slice = (arguments["slice"] as? NSNumber)?.uintValue ?? 0
        guard let url = try dylixCResult({ TFAIBinarySliceURL(binary, slice, $0) }) else {
            // SliceURL 失败时按其契约会设置 NSError 并由 dylixCResult
            // 抛出；无错误又无 URL 属不应发生路径，兜底报错。
            throw NSError(domain: "Dylix.ToolRouter", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "二进制切片生成失败",
            ])
        }
        return try unwrap(await DylixSandboxOps.analyze(
            sessionId: sessionID, fileURL: url, arguments: arguments))
    }

    /// 当前会话已选二进制输入（toolContext binaryIDs）。Dylix 侧由
    /// AIRuntime.selectedBinaryInputs 从附件清单读；新底座里由调用方
    /// 在构造 backend 时通过 selectedBinaryInputsProvider 注入，
    /// 未注入时为空（→ binary 工具全部报“请先附加”）。
    var selectedBinaryInputsProvider: (() -> Set<String>)?
    func selectedBinaryInputs() -> Set<String> {
        selectedBinaryInputsProvider?() ?? []
    }

    func executeWebTools(name: String, arguments: [String: Any]) async throws -> String {
        // AIRuntime.m:389：TFAIWebTools 新实例，后台队列执行。
        let result = try await Task.detached(priority: .userInitiated) {
            let web = TFAIWebTools()
            return try web.execute(name, arguments: arguments)
        }.value
        return try jsonString(of: result)
    }

    func executeWebBrowse(arguments: [String: Any], sessionID: String,
                          approved: Bool) async throws -> DylixToolOutcome {
        // AIRuntime.m web_browse 分支：手动登录期间全部暂停；
        // tabs/new_tab/select_tab/close_tab 直接处理；click/type/select/
        // screenshot 是交互，需要确认（router 层已保证 approved）。
        if TFAIReadOnlyBrowser.aiBlocked(forSession: sessionID) {
            throw NSError(domain: "Dylix.ToolRouter", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "手动登录或清理期间，本会话所有 AI 网页工具暂停",
            ])
        }
        let action = arguments["action"] as? String ?? ""
        switch action {
        case "tabs":
            let tabs = TFAIReadOnlyBrowser.tabs(forSession: sessionID)
            return .result(try jsonString(of: ["tabs": tabs ?? []]))
        case "new_tab":
            guard TFAIReadOnlyBrowser.newTab(forSession: sessionID) else {
                throw NSError(domain: "Dylix.ToolRouter", code: 8, userInfo: [
                    NSLocalizedDescriptionKey: "标签不存在或数量已满",
                ])
            }
            return .result(try jsonString(of: ["tabs": TFAIReadOnlyBrowser.tabs(forSession: sessionID) ?? []]))
        case "select_tab", "close_tab":
            let tabID = arguments["tab_id"] as? String ?? ""
            guard TFAIReadOnlyBrowser.selectTab(tabID, session: sessionID) else {
                throw NSError(domain: "Dylix.ToolRouter", code: 8, userInfo: [
                    NSLocalizedDescriptionKey: "标签不存在或数量已满",
                ])
            }
            if action == "close_tab" {
                TFAIReadOnlyBrowser.closeTab(tabID, session: sessionID)
            }
            return .result(try jsonString(of: ["tabs": TFAIReadOnlyBrowser.tabs(forSession: sessionID) ?? []]))
        default:
            guard let browser = TFAIReadOnlyBrowser(forSession: sessionID) else {
                throw NSError(domain: "Dylix.ToolRouter", code: 9, userInfo: [
                    NSLocalizedDescriptionKey: "浏览器会话数量已满",
                ])
            }
            let result = try await awaitResult {
                browser.perform(arguments, completion: $0)
            }
            return .result(try jsonString(of: result))
        }
    }

    func executeMemory(name: String, arguments: [String: Any],
                       projectRoot: String, approved: Bool) async throws -> DylixToolOutcome {
        if name == "agent_memory_append" {
            // AIRuntime.m：敏感内容拒绝 + 原生二次确认（router 层已保证
            // approved；这里再做内容检查，不依赖调用方）。
            let text = arguments["text"] as? String ?? ""
            if TFAIAttachmentSensitive(text) {
                throw NSError(domain: "Dylix.ToolRouter", code: 10, userInfo: [
                    NSLocalizedDescriptionKey: "记忆追加需要人工确认，且不能含疑似秘密内容",
                ])
            }
            // appendDaily 是 ObjC 方法：NSError ** 按约定导入为
            // throws 且无返回值（BOOL 只是成功指示），保存失败时
            // ObjC 层直接抛出它自己的 NSError。
            try TFAIAgentContext.appendDaily(
                text,
                identifier: arguments["id"] as? String ?? "",
                expected: arguments["expected_sha256"] as? String ?? "")
            return .result(try jsonString(of: [
                "saved": true,
                "id": arguments["id"] as? String ?? "",
                "local": true,
            ]))
        }
        let result = try TFAIAgentContext.memoryResult(arguments, root: projectRoot)
        return .result(try jsonString(of: result))
    }

    func executeSkillRead(arguments: [String: Any], projectRoot: String) async throws -> String {
        guard arguments.count == 1, let skillID = arguments["id"] as? String else {
            throw NSError(domain: "Dylix.ToolRouter", code: 12, userInfo: [
                NSLocalizedDescriptionKey: "技能参数格式有误。",
            ])
        }
        let result = try TFAIAgentContext.readSkill(skillID, root: projectRoot)
        return try jsonString(of: result)
    }

    func executeBinary(name: String, arguments: [String: Any]) async throws -> String {
        // AIRuntime.m binary_inspect 分支：binary_id 必须在已选输入里。
        // binary_obfuscation_scan 由 router 改写后也进这里（action 字段
        // 已被改成 obfuscation_scan）。
        let binary = arguments["binary_id"] as? String ?? ""
        guard selectedBinaryInputs().contains(binary) else {
            throw NSError(domain: "Dylix.ToolRouter", code: 13, userInfo: [
                NSLocalizedDescriptionKey: "此二进制尚未附加到当前会话",
            ])
        }
        let result = try await Task.detached(priority: .userInitiated) { () -> [AnyHashable: Any]? in
            try dylixCResult { TFAIBinaryExecute(binary, arguments, $0) }
        }.value
        return try jsonString(of: result)
    }

    func executeClassDump(name: String, arguments: [String: Any]) async throws -> String {
        if name == "classdump_export" {
            guard arguments.count == 1, let input = arguments["input_id"] as? String else {
                throw NSError(domain: "Dylix.ToolRouter", code: 14, userInfo: [
                    NSLocalizedDescriptionKey: "请使用用户在当前会话附加的 IPA input_id",
                ])
            }
            // 已选 IPA 输入校验：调用方通过 selectedClassDumpInputsProvider 注入。
            guard (selectedClassDumpInputsProvider?() ?? []).contains(input) else {
                throw NSError(domain: "Dylix.ToolRouter", code: 14, userInfo: [
                    NSLocalizedDescriptionKey: "请使用用户在当前会话附加的 IPA input_id",
                ])
            }
            let progress = Progress(totalUnitCount: 100)
            let result = try await Task.detached(priority: .userInitiated) { () -> [AnyHashable: Any]? in
                // TFAIClassDumpExecute(inputID, cancel, progress, &error)
                // 是 C 函数：NSError ** 保留显式出参，不导入为 throws；
                // progress block 为 (Double, String?)。
                try dylixCResult { TFAIClassDumpExecute(input, progress, { _, _ in }, $0) }
            }.value
            return try jsonString(of: result)
        }
        guard let job = arguments["job_id"] as? String else {
            throw NSError(domain: "Dylix.ToolRouter", code: 15, userInfo: [
                NSLocalizedDescriptionKey: "此头文件目录尚未由用户附加到当前会话",
            ])
        }
        guard (selectedClassDumpJobsProvider?() ?? []).contains(job) else {
            throw NSError(domain: "Dylix.ToolRouter", code: 15, userInfo: [
                NSLocalizedDescriptionKey: "此头文件目录尚未由用户附加到当前会话",
            ])
        }
        let result = try await Task.detached(priority: .userInitiated) { () -> [AnyHashable: Any]? in
            try dylixCResult { TFAIClassDumpRead(job, arguments, $0) }
        }.value
        return try jsonString(of: result)
    }

    /// 已选 IPA 输入 / 头文件任务（toolContext ipaIDs / headerIDs），
    /// 由调用方注入；未注入时为空。
    var selectedClassDumpInputsProvider: (() -> Set<String>)?
    var selectedClassDumpJobsProvider: (() -> Set<String>)?

    func executeFlex(name: String, arguments: [String: Any],
                     sessionID: String, approved: Bool) async throws -> DylixToolOutcome {
        if name == "flex_current_context" {
            guard let snapshot = DXFlexBridge.shared().context(forSession: sessionID) else {
                throw NSError(domain: "Dylix.ToolRouter", code: 16, userInfo: [
                    NSLocalizedDescriptionKey: "FLEX 现场已过期，请在目标 App 重新选择对象",
                ])
            }
            return .result(try jsonString(of: snapshot))
        }
        var wire = arguments
        let operation = wire.removeValue(forKey: "operation") as? String ?? ""
        let result = try await awaitResult {
            DXFlexBridge.shared().enqueue(forSession: sessionID, operation: operation,
                                          arguments: wire, completion: $0)
        }
        return .result(try jsonString(of: result))
    }

    func executeIsolation(name: String, arguments: [String: Any],
                          approved: Bool) async throws -> DylixToolOutcome {
        // TFAIToolIsolation：prepare → 前台人工确认 → execute(approved:)。
        // router 层已保证 approved（user_ask confirm）；未确认时不执行。
        let call: [String: Any] = ["name": name, "arguments": arguments]
        let plan = try TFAIToolIsolation.shared().prepare(call as [AnyHashable: Any])
        let result = try TFAIToolIsolation.shared().execute(plan, approved: approved)
        return .result(try jsonString(of: result))
    }

    func executeAppControls(name: String, arguments: [String: Any],
                            approved: Bool) async throws -> DylixToolOutcome {
        if name == "read_app_state" {
            var state = TFAIAppState() ?? [:]
            // AIRuntime.m：read_app_state 返回里附 availableTools /
            // applicationActions / toolRegistry。availableTools 由调用方
            // 在 availableToolNamesProvider 里提供（本轮下发表）。
            state["availableTools"] = availableToolNamesProvider?() ?? []
            return .result(try jsonString(of: state))
        }
        // set_app_settings：先校验，校验通过再应用并读回实际值。
        guard arguments.count == 1,
              let changes = arguments["changes"] as? [String: Any] else {
            throw NSError(domain: "Dylix.ToolRouter", code: 17, userInfo: [
                NSLocalizedDescriptionKey: "应用设置参数格式有误",
            ])
        }
        _ = try dylixCResult { TFAIValidateAppSettings(changes, $0) }
        var result = try dylixCResult { TFAIApplyAppSettings(changes, $0) } ?? [:]
        result["availableTools"] = availableToolNamesProvider?() ?? []
        return .result(try jsonString(of: result))
    }

    /// 本轮下发的工具名（供 read_app_state 的 availableTools 字段）。
    var availableToolNamesProvider: (() -> [String])?

    func executeAppAction(arguments: [String: Any], projectRoot: String,
                          projectID: String, sessionID: String,
                          approved: Bool) async throws -> DylixToolOutcome {
        var isWrite = ObjCBool(false)
        let valid = try dylixCResult { TFAIActionValidate(arguments, &isWrite, $0) }
        guard valid else {
            throw NSError(domain: "Dylix.ToolRouter", code: 18, userInfo: [
                NSLocalizedDescriptionKey: "应用操作参数有误",
            ])
        }
        // 写操作在只读模式下由 router 的注册层拦截（set_app_settings
        // 不下发、app_action 的写动作在 TFAIActionValidate 侧按
        // recoveryReadOnly 拒绝）；这里只执行校验通过的调用。
        let result = try await awaitResult {
            TFAIActionExecute(arguments, projectRoot, projectID, sessionID, $0)
        }
        return .result(try jsonString(of: result))
    }

    func executeDevelopmentGuide(arguments: [String: Any]) throws -> String {
        let result = try dylixCResult { TFAIDevelopmentGuide(arguments, $0) }
        return try jsonString(of: result)
    }

    func executeContextRead(arguments: [String: Any],
                            historyMessages: [[String: Any]]) throws -> String {
        let result = try TFAIContextProjection.read(arguments,
                                                    messages: historyMessages)
        return try jsonString(of: result)
    }

    func executeAttachment(arguments: [String: Any]) async throws -> String {
        let references = TFAIToolValidReferences(
            attachmentReferencesProvider?() ?? [:])
        let result = try await Task.detached(priority: .userInitiated) { () -> [AnyHashable: Any]? in
            try dylixCResult { TFAIReadAttachmentReferences(references ?? [:], arguments, $0) }
        }.value
        return try jsonString(of: result)
    }

    func executeProjectBridge(name: String, arguments: [String: Any],
                              approved: Bool) async throws -> DylixToolOutcome {
        guard let bridge = projectBridge else {
            throw NSError(domain: "Dylix.ToolRouter", code: 19, userInfo: [
                NSLocalizedDescriptionKey: "项目服务未连接",
            ])
        }
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[AnyHashable: Any], Error>) in
            bridge(name, arguments) { dict, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: dict ?? [:])
                }
            }
        }
        // AIRuntime.m：写操作成功后要校验返回的 root 是有效目录，
        // 并把 root 从返回给模型的结果里去掉（不泄露主机路径）。
        var publicResult = result
        if name != "list_projects" {
            guard let root = result["root"] as? String,
                  FileManager.default.fileExists(atPath: root) else {
                throw NSError(domain: "Dylix.ToolRouter", code: 20, userInfo: [
                    NSLocalizedDescriptionKey: "项目服务未返回有效目录",
                ])
            }
            publicResult.removeValue(forKey: "root")
        }
        return .result(try jsonString(of: publicResult))
    }

    func executeBuildTasks(projectRoot: String) throws -> String {
        // AIRuntime.m agent_build_tasks 分支：只返回当前项目的任务，
        // 且只保留 id/name/state/stage/progress/createdAt/startedAt/finishedAt。
        var tasks: [[String: Any]] = []
        for task in TFAIBuildQueue.shared().tasks as? [[String: Any]] ?? [] {
            guard (task["root"] as? String) == projectRoot else { continue }
            var pub: [String: Any] = [:]
            for key in ["id", "name", "state", "stage", "progress", "createdAt", "startedAt", "finishedAt"] {
                if let value = task[key] { pub[key] = value }
            }
            tasks.append(pub)
        }
        return try jsonString(of: ["tasks": tasks])
    }

    func executeRemoteStatus() throws -> String {
        let result = TFAIToolRemoteStatus()
        return try jsonString(of: result)
    }
}
