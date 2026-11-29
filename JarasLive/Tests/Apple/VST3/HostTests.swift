import Foundation
import AVFoundation
import AppKit
import CoreFoundation
let application = NSApplication.shared
let path = CommandLine.arguments[1]
var scanError: NSError?
let catalog = JarasVST3.scan(path, error: &scanError)
precondition(scanError == nil)
precondition(catalog.count == 1 && catalog[0]["name"] as? String == "Gain fixture")
let module = CFBundleCreate(kCFAllocatorDefault, URL(fileURLWithPath: path) as CFURL)!
do {
    let node = JarasVST3.makeNode()
    let spec: [String: Any] = ["id": "retention", "classID": catalog[0]["classID"]!, "path": path, "bypassed": false]
    for _ in 0..<3 {
        try JarasVST3.configure(node, plugins: [spec])
        precondition(JarasVST3.isPluginLoaded(node, identifier: "retention"))
        try JarasVST3.configure(node, plugins: [])
        precondition(!JarasVST3.isPluginLoaded(node, identifier: "retention"), "The removed instance must leave the chain immediately")
        precondition(CFBundleIsExecutableLoaded(module), "A VST3 executable must stay available to deferred Cocoa cleanup")
    }
}
print("VST3_LAST_INSTANCE_REMOVED_AND_MODULE_KEPT_LOADED_OK")
let engine = AVAudioEngine(), format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
var sourceLevels: [Float] = [0.2, 0.2]
let source = AVAudioSourceNode(format: format) { silent, _, frames, list in
    silent.pointee = false
    for (channel, b) in UnsafeMutableAudioBufferListPointer(list).enumerated() { b.mData!.assumingMemoryBound(to: Float.self).update(repeating: sourceLevels[min(channel, 1)], count: Int(frames)) }
    return noErr
}
let plugin = JarasVST3.makeNode(); engine.attach(source); engine.attach(plugin)
engine.connect(plugin, to: engine.mainMixerNode, format: format); engine.connect(source, to: plugin, format: format)
var spec: [String: Any] = ["id": "fixture", "classID": catalog[0]["classID"]!, "path": path, "bypassed": false]
precondition(!JarasVST3.isPluginLoaded(plugin, identifier: "fixture"), "An empty AU wrapper is not a loaded plugin")
var missingSpec = spec; missingSpec["path"] = path + "/does-not-exist.vst3"
do { try JarasVST3.configure(plugin, plugins: [missingSpec]); preconditionFailure("Missing module must fail") } catch { }
precondition(!JarasVST3.isPluginLoaded(plugin, identifier: "fixture"))
precondition(JarasVST3.state(plugin, identifier: "fixture") == nil)
try JarasVST3.configure(plugin, plugins: [spec])
precondition(JarasVST3.isPluginLoaded(plugin, identifier: "fixture"))
let editor = JarasVST3.editor(plugin, identifier: "fixture")!
precondition(editor.window == nil && editor.frame.size == NSSize(width: 32, height: 32), "the plugin must wait for its actual Cocoa parent window")
let editorWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 32, height: 32), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
let editorParent = NSView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
editorWindow.contentView = editorParent
editorParent.addSubview(editor)
editorWindow.orderFront(nil)
RunLoop.main.run(until: Date().addingTimeInterval(0.02))
precondition(editor.frame.size == NSSize(width: 980, height: 660), "deferred plugin resize determines the opening editor dimensions: \(editor.frame.size), window=\(editor.window != nil)")
editor.setFrameSize(NSSize(width: 20, height: 20))
precondition(editor.frame.size == NSSize(width: 320, height: 200), "native editor constraints are respected before applying its frame")
editorWindow.contentView = nil
editorWindow.orderOut(nil)
print("VST3_NATIVE_EDITOR_DEFERRED_INITIAL_SIZE_AND_RESIZE_CONSTRAINTS_OK")
engine.prepare(); try engine.start()
let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
func peak() throws -> Float {
    for _ in 0..<8 { let status = try engine.renderOffline(512, to: buffer); precondition(status == .success) }
    return abs(buffer.floatChannelData![0][100])
}
func check(_ expected: Float, _ message: String = "DSP level") throws { let result = try peak(); precondition(abs(result-expected) < 0.00001, message + ": \(result) vs \(expected)") }
try check(0.1)
let aliasFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: aliasFolder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: aliasFolder) }
let alias = aliasFolder.appendingPathComponent("GainAlias.vst3")
try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: URL(fileURLWithPath: path))
for scanPath in [path, alias.path, path] {
    var rescanError: NSError?
    let again = JarasVST3.scan(scanPath, error: &rescanError)
    precondition(rescanError == nil && again.count == 1)
    try check(0.1, "rescanning a loaded VST3, including a path alias, must preserve its live module and PCM")
    precondition(JarasVST3.state(plugin, identifier: "fixture") != nil)
}
print("VST3_RESCAN_LOADED_MODULE_AND_PATH_ALIAS_PRESERVE_PROCESSOR_AND_PCM_OK")
func inputSilenceMask() -> UInt64 {
    let state = JarasVST3.state(plugin, identifier: "fixture")!
    let bytes = Data(base64Encoded: state["componentState"] as! String)!
    return bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) }
}
precondition(inputSilenceMask() == 0, "audible channels are never marked silent")
sourceLevels = [0, 0.2]; try check(0)
precondition(inputSilenceMask() == 1, "silence is reported independently per channel")
sourceLevels = [0, 0]; try check(0)
precondition(inputSilenceMask() == 3, "a silent stereo block reaches the plugin with both flags")
JarasVST3.sendMIDI(plugin, status: 0x90, data1: 60, data2: 100)
try check(0.125, "silent input must still render MIDI-generated audio")
JarasVST3.silence(plugin); try check(0)
sourceLevels = [0.2, 0.2]; try check(0.1)
precondition(inputSilenceMask() == 0, "resuming input clears the silence flags immediately")
print("VST3_CHANNEL_SILENCE_FLAGS_AND_MIDI_DURING_SILENCE_OK")
// A Windows .jl must resolve the same processor locally and restore its state.
let savedPaths = UserDefaults.standard.object(forKey: "jaras.plugins.paths")
let savedCatalog = UserDefaults.standard.object(forKey: "jaras.plugins.catalog")
UserDefaults.standard.set([URL(fileURLWithPath: path).deletingLastPathComponent().path], forKey: "jaras.plugins.paths")
UserDefaults.standard.removeObject(forKey: "jaras.plugins.catalog")
do {
    defer {
        if let savedPaths { UserDefaults.standard.set(savedPaths, forKey: "jaras.plugins.paths") } else { UserDefaults.standard.removeObject(forKey: "jaras.plugins.paths") }
        if let savedCatalog { UserDefaults.standard.set(savedCatalog, forKey: "jaras.plugins.catalog") } else { UserDefaults.standard.removeObject(forKey: "jaras.plugins.catalog") }
    }
    let portableNode = JarasVST3.makeNode()
    var portableSpec = spec
    portableSpec["path"] = "C:\\Program Files\\Common Files\\VST3\\GainFixture.vst3"
    let state = JarasVST3.state(plugin, identifier: "fixture")!
    for (key,value) in state { portableSpec[key as! String] = value }
    try JarasVST3.configure(portableNode, plugins: [portableSpec])
    precondition(JarasVST3.isPluginLoaded(portableNode, identifier: "fixture"))
    precondition(JarasVST3.state(portableNode, identifier: "fixture")?["componentState"] as? String == state["componentState"] as? String)
    var mismatch = portableSpec; mismatch["classID"] = String(repeating: "0", count: 32)
    let wrongNode = JarasVST3.makeNode()
    do { try JarasVST3.configure(wrongNode, plugins: [mismatch]); preconditionFailure("A matching filename cannot substitute a different plugin class") } catch { }
    precondition(!JarasVST3.isPluginLoaded(wrongNode, identifier: "fixture"))
    // The indexed class also resolves renamed or nested bundles.
    let entry: [String: String] = ["classID": spec["classID"] as! String, "path": path]
    UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: [entry]), forKey: "jaras.plugins.catalog")
    portableSpec["path"] = "D:\\Old Computer\\RenamedPlugin.vst3"
    let indexedNode = JarasVST3.makeNode()
    try JarasVST3.configure(indexedNode, plugins: [portableSpec])
    precondition(JarasVST3.isPluginLoaded(indexedNode, identifier: "fixture"))
}
print("VST3_WINDOWS_PROJECT_LOCAL_CLASS_RESOLUTION_PRESET_PRESERVATION_AND_MISMATCH_REJECTION_OK")
let original = JarasVST3.state(plugin, identifier: "fixture")!
JarasVST3.setParameter(plugin, identifier: "fixture", parameter: 0, value: 0.25)
try check(0.05)
for (key, value) in original { spec[key as! String] = value }
try JarasVST3.configure(plugin, plugins: [spec])
try check(0.1, "saved state restores the same plugin instance")
spec["bypassed"] = true; try JarasVST3.configure(plugin, plugins: [spec])
try check(0.2)
spec["bypassed"] = false; try JarasVST3.configure(plugin, plugins: [spec])
JarasVST3.sendMIDI(plugin, status: 0x90, data1: 60, data2: 100)
try check(0.225)
JarasVST3.silence(plugin)
try check(0.1)
spec["category"] = "Instrument"
try JarasVST3.configure(plugin, plugins: [])
try JarasVST3.configure(plugin, plugins: [spec])
JarasVST3.sendMIDI(plugin, status: 0x90, data1: 60, data2: 100)
try check(0.3, "unarmed instrument rejects new notes while keeping its DSP active")
JarasVST3.instrumentMIDIInput(plugin, enabled: true)
JarasVST3.sendMIDI(plugin, status: 0x90, data1: 60, data2: 100)
try check(0.425)
JarasVST3.instrumentMIDIInput(plugin, enabled: false)
try check(0.425, "disarming never cuts an existing instrument note")
JarasVST3.sendMIDI(plugin, status: 0x80, data1: 60, data2: 0)
try check(0.3, "note-off continues arriving while unarmed")
JarasVST3.sendMIDI(plugin, status: 0x90, data1: 61, data2: 100)
try check(0.3, "further note-ons are blocked after disarming")
JarasVST3.instrumentMIDIInput(plugin, enabled: true)
JarasVST3.sendMIDI(plugin, status: 0x90, data1: 62, data2: 100)
try check(0.425)
JarasVST3.instrumentMIDIInput(plugin, enabled: false)
JarasVST3.sendMIDI(plugin, status: 0x90, data1: 62, data2: 0)
try check(0.3, "zero-velocity note-on remains a valid note-off after disarming")
JarasVST3.instrumentMIDIInput(plugin, enabled: true)
JarasVST3.sendMIDI(plugin, status: 0xb0, data1: 64, data2: 127)
JarasVST3.sendMIDI(plugin, status: 0x90, data1: 60, data2: 100)
try check(0.425)
JarasVST3.instrumentMIDIInput(plugin, enabled: false)
JarasVST3.sendMIDI(plugin, status: 0x80, data1: 60, data2: 0)
try check(0.425, "sustain keeps the disarmed VST3 note sounding")
JarasVST3.sendMIDI(plugin, status: 0xb0, data1: 64, data2: 0)
try check(0.3, "sustain-up reaches the VST3 after disarming")
print("VST3_REC_ARM_NEW_NOTES_ONLY_EXISTING_AUDIO_AND_NOTE_OFF_CONTINUE_OK")
let midiClock=Double(engine.manualRenderingSampleTime)/48000
JarasVST3.setSequence(plugin, notes: [["start":0.01,"end":0.02,"pitch":60,"velocity":100,"channel":1]])
JarasVST3.sequenceClock(plugin, head:0, position:0, clock:midiClock, running:true, loopStart:0, loopEnd:0)
let midiStatus = try engine.renderOffline(512, to:buffer)
precondition(midiStatus == .success)
precondition(abs(buffer.floatChannelData![0][479]-0.3)<0.00001 && abs(buffer.floatChannelData![0][480]-0.425)<0.00001, "MIDI item starts at its exact VST3 sample offset while REC is off")
let midiOffStatus = try engine.renderOffline(512, to:buffer)
precondition(midiOffStatus == .success)
precondition(abs(buffer.floatChannelData![0][447]-0.425)<0.00001 && abs(buffer.floatChannelData![0][448]-0.3)<0.00001, "MIDI item ends at its exact VST3 sample offset")
JarasVST3.sequenceClock(plugin, head:0, position:0, clock:0, running:false, loopStart:0, loopEnd:0)
JarasVST3.setSequence(plugin, notes: [])
print("VST3_MIDI_ITEM_SAMPLE_ACCURATE_ON_OFF_WITHOUT_RECORD_ARM_OK")
try JarasVST3.configure(plugin, plugins: [])
try check(0.2)
engine.stop()
print("VST3_SCAN_STEREO_DSP_STATE_RESTORE_PARAMETERS_BYPASS_MIDI_AND_REMOVAL_OK")
