import AppKit
import ApplicationServices
import Darwin

let usage = """
    Usage: tuna-ax focus TAG
           tuna-ax --pid PID --start-epoch SECONDS --app ABSOLUTE.app COMMAND
      focus TAG                 print the pointer, frontmost app and AX-focused app
      dump                      print the monitor windows' AX tree
      press [--role R] [--contains] LABEL   AXPress the unique control labeled LABEL
      select [--role R] LABEL               set AXSelected on the unique control labeled LABEL
      menu PICKER OPTION [--window PREFIX] [--disabled LABEL]
                                          AXPress a visible picker and its enabled option
      output                              print the Retained output text, visible run only
    Exits 3 if the app rejects the action itself, and 1 for any other failure.
    LABEL matches an AXTitle, AXDescription or AXHelp exactly, or with a trailing
    count (\"Queued\" matches \"Queued 1\"); with --contains, any of them may contain it.
    """

func fail(_ message: String, status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("tuna-ax: \(message)\n".utf8))
    exit(status)
}

var args = Array(CommandLine.arguments.dropFirst())

func take(_ name: String) -> String? {
    guard let index = args.firstIndex(of: name) else { return nil }
    guard index + 1 < args.count else { fail("\(name) needs a value\n\(usage)") }
    let value = args[index + 1]
    args.removeSubrange(index...index + 1)
    return value
}

let pid = take("--pid").flatMap { pid_t($0) } ?? 0
let startEpoch = take("--start-epoch").flatMap { Int($0) } ?? -1
let appPath = take("--app") ?? ""
let role = take("--role")
let mode = take("--mode") ?? "hidden"
let disabled = take("--disabled")
let windowPrefix = take("--window")
let containing = args.contains("--contains")
args.removeAll { $0 == "--contains" }
let arity = ["dump": 1, "focus": 2, "press": 2, "select": 2, "menu": 3, "output": 1]
guard let command = args.first, arity[command] == args.count else { fail(usage) }
let label = args.count > 1 ? args[1] : nil
guard command == "focus" || (pid > 0 && startEpoch >= 0 && !appPath.isEmpty) else { fail(usage) }

func verifyIdentity() {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
        fail("PID \(pid) is not running or cannot be inspected")
    }
    guard Int(info.pbi_start_tvsec) == startEpoch else {
        fail("PID \(pid) started at \(info.pbi_start_tvsec), not \(startEpoch); refusing to act")
    }
    var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { fail("cannot read PID \(pid)'s executable") }
    let actual = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().path
    let expected = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/MacOS/TunaMonitor")
        .resolvingSymlinksInPath().path
    guard actual == expected else { fail("PID \(pid) runs \(actual), not \(expected); refusing to act") }
}

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
}

func text(_ element: AXUIElement, _ name: String) -> String? {
    guard let string = value(element, name) as? String, !string.isEmpty else { return nil }
    return string
}

func children(_ element: AXUIElement, _ name: String = kAXChildrenAttribute) -> [AXUIElement] {
    value(element, name) as? [AXUIElement] ?? []
}

func actions(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
    return names as? [String] ?? []
}

func walk(_ root: AXUIElement, _ visit: (AXUIElement, Int) -> Void) {
    var stack = [(root, 0)]
    var seen = 0
    while let (element, depth) = stack.popLast(), seen < 20_000 {
        seen += 1
        visit(element, depth)
        if depth < 60 { stack.append(contentsOf: children(element).reversed().map { ($0, depth + 1) }) }
    }
}

func matches(_ element: AXUIElement, _ wanted: String) -> Bool {
    if let role, text(element, kAXRoleAttribute) != role { return false }
    for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
        guard let candidate = text(element, name) else { continue }
        if candidate == wanted || (containing && candidate.contains(wanted)) { return true }
        if candidate.hasPrefix(wanted + " "), Int(candidate.dropFirst(wanted.count + 1)) != nil { return true }
    }
    return false
}

func describe(_ element: AXUIElement) -> String {
    [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap { text(element, $0) }
        .joined(separator: " | ")
}

var pointerSampledAt = Date()

func environment() -> [String: Any] {
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    let mouse = NSEvent.mouseLocation
    pointerSampledAt = Date()
    var snapshot: [String: Any] = ["pointer": [Double(mouse.x), Double(mouse.y)]]
    if let front = NSWorkspace.shared.frontmostApplication {
        snapshot["frontmost"] = "\(front.bundleIdentifier ?? "?") pid \(front.processIdentifier)"
    }
    if let focused = value(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute) {
        var focusedPid: pid_t = 0
        AXUIElementGetPid(focused as! AXUIElement, &focusedPid)
        snapshot["axFocusedPid"] = Int(focusedPid)
    }
    return snapshot
}

guard AXIsProcessTrusted() else {
    fail(
        "this process is not trusted for Accessibility (AXIsProcessTrusted() is false). "
            + "Not prompting; ask the user whether to grant it to the app that runs this shell.")
}
func emit(_ record: [String: Any]) {
    var stamped = record
    stamped["at"] = ISO8601DateFormatter().string(from: Date())
    let json = try! JSONSerialization.data(withJSONObject: stamped, options: [.sortedKeys])
    print(String(decoding: json, as: UTF8.self))
}

if command == "focus" {
    emit(["command": "focus", "tag": label!, "state": environment()])
    exit(0)
}
verifyIdentity()
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 3)
let windows = children(app, kAXWindowsAttribute)
guard !windows.isEmpty else { fail("PID \(pid) exposes no AX windows") }
guard !["menu", "output"].contains(command) || mode == "visible" else {
    fail("\(command) requires a consented visible run")
}

if command == "dump" {
    for window in windows {
        walk(window) { element, depth in
            var line = String(repeating: "  ", count: depth) + describe(element)
            if let help = text(element, kAXHelpAttribute) { line += " (help: \(help.prefix(120)))" }
            if let current = value(element, kAXValueAttribute) {
                line += " = \(String(describing: current).prefix(120))"
            }
            let names = actions(element).filter { !$0.hasPrefix("AXScroll") }
            if !names.isEmpty { line += " [\(names.joined(separator: ","))]" }
            print(line)
        }
    }
    exit(0)
}

func find(in roots: [AXUIElement], where predicate: (AXUIElement) -> Bool) -> [AXUIElement] {
    var found: [AXUIElement] = []
    for root in roots {
        walk(root) { element, _ in
            if predicate(element), !found.contains(where: { CFEqual($0, element) }) { found.append(element) }
        }
    }
    return found
}

if command == "output" {
    let fields = find(in: windows) {
        text($0, kAXRoleAttribute) == kAXTextAreaRole && matches($0, "Retained output")
    }
    guard fields.count == 1, let output = text(fields[0], kAXValueAttribute) else {
        fail("expected one nonempty Retained output text area")
    }
    print(output)
    exit(0)
}

let before = environment()
let beforeSampledAt = pointerSampledAt
let wanted = label!
let roots =
    windowPrefix.map { prefix in
        windows.filter { text($0, kAXTitleAttribute)?.hasPrefix(prefix) == true }
    } ?? windows
func matchesPicker(_ element: AXUIElement, label: String) -> Bool {
    guard text(element, kAXRoleAttribute) == kAXPopUpButtonRole else { return false }
    if matches(element, label) { return true }
    guard let parent = value(element, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID()
    else { return false }
    let siblings = children(parent as! AXUIElement)
    guard let index = siblings.firstIndex(where: { CFEqual($0, element) }), index > 0 else { return false }
    let preceding = siblings[index - 1]
    return text(preceding, kAXRoleAttribute) == kAXStaticTextRole && text(preceding, kAXValueAttribute) == label
}

let found = find(in: roots) {
    command == "menu" ? matchesPicker($0, label: wanted) : matches($0, wanted)
}
guard found.count == 1 else {
    fail(
        "\(found.count) controls match \"\(wanted)\"\(role.map { " with role \($0)" } ?? ""): "
            + found.map(describe).joined(separator: "; "))
}
let control = found[0]

func press(_ element: AXUIElement) -> AXError {
    guard actions(element).contains(kAXPressAction) else {
        fail("\(describe(element)) does not support \(kAXPressAction); not falling back to the pointer")
    }
    verifyIdentity()
    return AXUIElementPerformAction(element, kAXPressAction as CFString)
}

func lastHidMouseMove() -> Date {
    let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    let idle = types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min()!
    return Date().addingTimeInterval(-idle)
}

var error: AXError
switch command {
case "press":
    if [kAXPopUpButtonRole, kAXMenuButtonRole, kAXMenuItemRole].contains(text(control, kAXRoleAttribute) ?? "") {
        fail("use menu on a consented visible run; refusing a generic menu press")
    }
    error = press(control)
case "menu":
    guard NSRunningApplication(processIdentifier: pid)?.isHidden == false else {
        fail("the candidate is hidden; refusing to open \(wanted)")
    }
    let openError = press(control)
    emit(["command": "AXPress menu", "control": describe(control), "axError": Int(openError.rawValue)])
    // AppKit can keep AXPress pending until the native menu closes.
    guard openError == .success || openError == .cannotComplete else {
        fail("opening \(wanted) failed with AXError \(openError.rawValue)")
    }
    var items: [AXUIElement] = []
    for _ in 0..<20 where items.isEmpty {
        items = find(in: children(control)) { text($0, kAXRoleAttribute) == kAXMenuItemRole }
        if items.isEmpty { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    }
    let state: [[String: Any]] = items.map { item in
        [
            "label": text(item, kAXTitleAttribute) ?? text(item, kAXDescriptionAttribute) ?? "",
            "enabled": value(item, kAXEnabledAttribute) ?? kCFNull!,
        ]
    }
    emit(["command": "inspect menu", "control": wanted, "items": state])
    if let disabled {
        let matches = items.filter { matches($0, disabled) }
        guard matches.count == 1, (value(matches[0], kAXEnabledAttribute) as? Bool) == false else {
            fail("expected exactly one disabled option \(disabled) in \(wanted)")
        }
    }
    let option = args[2]
    let choices = items.filter { matches($0, option) }
    guard choices.count == 1, (value(choices[0], kAXEnabledAttribute) as? Bool) == true else {
        fail("expected exactly one enabled option \(option) in \(wanted)")
    }
    error = press(choices[0])
default:
    var settable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(control, kAXSelectedAttribute as CFString, &settable) == .success,
        settable.boolValue
    else {
        fail("\(describe(control)) does not allow setting \(kAXSelectedAttribute); not falling back to the pointer")
    }
    verifyIdentity()
    error = AXUIElementSetAttributeValue(control, kAXSelectedAttribute as CFString, kCFBooleanTrue)
}
let after = environment()
let focusUnchanged = ["frontmost", "axFocusedPid"].allSatisfy {
    NSDictionary(dictionary: before)[$0] as? NSObject == NSDictionary(dictionary: after)[$0] as? NSObject
}
let pointerUnchanged = (before["pointer"] as? [Double]) == (after["pointer"] as? [Double])
let lastMove = lastHidMouseMove()
// The last move, not the first: while the user keeps moving, it falls just after the second sample.
let mouseInput = lastMove >= beforeSampledAt
emit([
    "command": command, "control": describe(control), "option": command == "menu" ? args[2] : "",
    "axError": Int(error.rawValue), "before": before,
    "after": after, "focusUnchanged": focusUnchanged, "pointerUnchanged": pointerUnchanged,
    "hardwareMouseMoveSinceFirstSample": mouseInput,
])
guard
    focusUnchanged
        || (mode == "visible" && (after["frontmost"] as? String)?.hasSuffix(" pid \(pid)") == true
            && (after["axFocusedPid"] as? Int) == Int(pid))
else { fail("the frontmost or focused app changed during \(command) \"\(wanted)\"") }
guard pointerUnchanged || mouseInput else {
    fail("the pointer moved during \(command) \"\(wanted)\" with no hardware mouse input")
}
guard error == .success else {
    fail("\(command) \"\(wanted)\" failed with AXError \(error.rawValue)", status: 3)
}
