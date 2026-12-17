import SwiftUI
import UIKit
struct DAWRemoteState {
 struct Track: Equatable, Identifiable {
  let id:UUID;var name:String;var mute=false;var solo=false;var pan=0.0;var volume=1.0
  var color:UInt32=0x338855;var nameColor:UInt32?=0xffffff;var emphasized:Bool?=false;var silenced:Bool?=false
  var instrumentIcon:String?=nil;var canMeter:Bool?=true;var linkedTrack:UUID?=nil;var parentTrack:UUID?=nil;var peakDB:Double? = -6
  func hasSameMixerControls(as other:Self)->Bool{self==other}
 }
}
enum DAWRemoteCommand { enum Action:String { case pan,volume,mute,solo,resetMeterPeak,tempo,pitch,phase } }
enum TrackKind { case standard,click,chords,teleprompt,teleprompt2;var isText:Bool{self == .chords || isTeleprompter};var isTeleprompter:Bool{self == .teleprompt || self == .teleprompt2} }
struct FixtureTrackRole { var rawValue = "other" }
struct FixtureAutomation { var visibleEnvelopes: [String] = [] }
struct FixturePlugin { var category = "Instrument" }
struct FixtureFX { var instrumentKeys: [String] = []; var externalPlugins: [FixturePlugin]?; var inserted: [String] = []; var allBypassed = false }
enum FixtureRecordingMode: Int { case audio = 2, midi = 0 }
struct Track {
 let id:UUID;var role = FixtureTrackRole();var kind:TrackKind = .standard;var parentTrackID:UUID? = nil
 var automation: FixtureAutomation? = nil
 var fx: FixtureFX?; var recordingChannels: Int?; var midiChannel: Int?; var recordingFormat: String?
 var recordingPostFader: Bool?; var recordingPostFX: Bool?; var inputMonitoring: Bool?; var recordingMonitoring: Bool?; var recordsOutput = false; var receivesMain = false
 var monitorsRecording: Bool { recordingMonitoring ?? (inputMonitoring != false) }
 func monitorsInput(armed: Bool) -> Bool { !receivesMain && (inputMonitoring == true || (armed && monitorsRecording)) }
 var recordingMode: FixtureRecordingMode { recordingChannels == 0 ? .midi : .audio }
}
struct DesktopToolbarSymbol: View {
 let name: String
 var body: some View { Image(systemName: "point.topleft.down.to.point.bottomright.curvepath") }
}
struct TrackGainReductionIndicator: View {
 let meter: TrackMeterLevel
 var body: some View { EmptyView() }
}
struct Song {var tracks:[Track]}
@MainActor final class ShowController: ObservableObject {
 @Published var current:Song?
 init(_ tracks:[Track]){current=Song(tracks:tracks)}
 func send(_ action:DAWRemoteCommand.Action,target:UUID){TouchProbe.shared.log(action.rawValue)}
 func sendMixerControl(_ action: DAWRemoteCommand.Action, target: UUID?, value: Double, preview: Bool = false) {
  if !preview { TouchProbe.shared.log(action.rawValue) }
 }
 func insertClickItems(track:UUID){TouchProbe.shared.log("insert")}
 var canDrop:Bool{true}
 func canDropTrack(_ source:UUID,on target:UUID,after:Bool)->Bool{source != target}
 func dropTrack(_ source:UUID,on target:UUID,before:UUID?,outsideGroup:Bool = false){TouchProbe.shared.log("reorder")}
 func mixerControlTargets(_ id: UUID) -> [Track] { current?.tracks.filter { $0.id == id } ?? [] }
 private func change(_ id: UUID, _ edit: (inout Track) -> Void) {
  guard var song = current, let index = song.tracks.firstIndex(where: { $0.id == id }) else { return }
  edit(&song.tracks[index]); current = song
 }
 func setRecordingChannels(_ id: UUID, channel: Int) { change(id) { $0.recordingChannels = channel } }
 func setMIDIChannel(_ id: UUID, channel: Int) { change(id) { $0.midiChannel = channel == 0 ? nil : channel } }
 func setRecordingFormat(_ id: UUID, format: String?) { change(id) { $0.recordingFormat = format } }
 func setRecordingStage(_ id: UUID, postFader: Bool? = nil, postFX: Bool? = nil, output: Bool? = nil) {
  change(id) { if let postFader { $0.recordingPostFader = postFader }; if let postFX { $0.recordingPostFX = postFX }; if let output { $0.recordsOutput = output } }
 }
 func setInputMonitoring(_ id: UUID, enabled: Bool) { change(id) { $0.recordingMonitoring = $0.monitorsRecording; $0.inputMonitoring = enabled } }
 func setRecordingMonitoring(_ id: UUID, enabled: Bool) { change(id) { $0.recordingMonitoring = enabled } }
}
struct MediaProcessingFormat {
 var bitrate = 320; var recordingDisplayName = "WAV 24-bit"
 static func load(_ key: String) -> Self { Self() }
}
@MainActor final class TrackRecording: ObservableObject {
 static let shared = TrackRecording()
 @Published var armState = RecordingArmState()
 var recording = false; var busy = false
 var armed: Set<UUID> { armState.armed }
 func setMode(_ mode: RecordingArmState.Mode, tracks: Set<UUID>, requiresAudioInput: Bool) {
  armState.set(mode, tracks: tracks); TouchProbe.shared.log("rec")
 }
}
extension View { func jarasHelp(_ help: String) -> some View { self } }
@MainActor final class TouchProbe:ObservableObject {
 static let shared=TouchProbe();@Published var event="none";@Published var selection=0;@Published var editing=false
 @Published var muted=false;@Published var solo=false
 func log(_ value:String){event=value}
}
struct TrackGroupButton:View {let show:ShowController;let project:UUID;let track:UUID;let parent:UUID?;var height:CGFloat=20;var body:some View {Button("Folder") {TouchProbe.shared.log("folder")}}}
enum JarasTheme {static let displayHex:UInt32=0x101010,lightDarkBackgroundHex:UInt32=0x242424; static let workspaceToolbar=Color(white:42.0/255); static let text=Color.white,green=Color.green,yellow=Color.yellow,mixer=Color(white:0.2),background=Color(white:0.086),panel=Color(white:0.114),display=Color(white:0.063),transportRed=Color.red,liveOffRed=Color.red,trackButton=Color.gray}
extension Color { init(hex: UInt32) { self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255) } }
func remoteColor(_ color:UInt32)->Color{.white}
enum TrackNameContrast{static func components(_ color:UInt32,emphasized:Bool)->(red:Double,green:Double,blue:Double){(0.2,0.5,0.3)}}
struct GroupTrackConnector:Shape {let last:Bool;func path(in r:CGRect)->Path{Path{p in p.move(to:.zero);p.addLine(to:CGPoint(x:0,y:r.height));p.addLine(to:CGPoint(x:r.width,y:r.height))}}}
@MainActor final class StemAudioPlayback {static let shared=StemAudioPlayback();func meter(for id:UUID)->Int{0}}
typealias TrackMeterLevel = Int
enum MixerMeterStyle {
    static let railThickness: CGFloat = 14
    static func railBackground(for theme: JarasInterfaceTheme) -> CGColor {
        let gray = (theme == .dark ? 10.0 : 36.0) / 255
        return CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1)
    }
}
struct IpadMixerMeter:View {let meter:Int;var preparesOffscreen=false;var compact=false;var linked=false;var body:some View{Color.green.allowsHitTesting(false).accessibilityElement().accessibilityLabel("Audio meter").accessibilityIdentifier("audio-meter")}}
enum DAWRemoteFaderScale {static func decibels(_ gain:Double)->Double{gain>0 ? 20*log10(gain) : -60};static func gain(_ db:Double)->Double{pow(10,db/20)}}
enum JarasLocalization {static func string(_ key:String)->String{key}}


// Distinguish the whole row from accessibility IDs inherited by its meters.
struct RowFrameProbe: UIViewRepresentable {
 final class Probe: UIView { override func hitTest(_ point:CGPoint,with event:UIEvent?)->UIView? {nil} }
 func makeUIView(context:Context)->Probe {let view=Probe();view.isAccessibilityElement=true;view.accessibilityIdentifier="normal-row-frame";view.accessibilityLabel="Track row frame";return view}
 func updateUIView(_ view:Probe,context:Context) {}
}
// PRODUCTION_ROW_CODE
@main struct TouchFixtureApp:App {var body:some Scene{WindowGroup{TouchFixtureView()}}}
struct TouchFixtureView:View {
 @ObservedObject var probe=TouchProbe.shared
 @StateObject private var reordering=IpadTrackReorderController()
 @StateObject private var show = ShowController([
  Track(id: UUID(uuidString:"00000000-0000-0000-0000-000000000001")!),
  Track(id: UUID(uuidString:"00000000-0000-0000-0000-000000000002")!, kind: .click),
  Track(id: UUID(uuidString:"00000000-0000-0000-0000-000000000003")!, kind: .chords),
  Track(id: UUID(uuidString:"00000000-0000-0000-0000-000000000004")!, kind: .teleprompt),
  Track(id: UUID(uuidString:"00000000-0000-0000-0000-000000000005")!, kind: .teleprompt2)
 ])
 @State private var rowWidth:CGFloat=450
 @State private var compactRows=false
 @State private var icons=false
 @State private var nativeSpecialRows=true
 let id=UUID(uuidString:"00000000-0000-0000-0000-000000000001")!
 let click=UUID(uuidString:"00000000-0000-0000-0000-000000000002")!
 let text=UUID(uuidString:"00000000-0000-0000-0000-000000000003")!
 var body:some View {
 VStack {
  RemoteStepFixture()
  HStack {
   Button("Toggle icons"){icons.toggle()}
   Button("Show Remote rows"){nativeSpecialRows.toggle()}
   Button("Compact 285"){rowWidth=285;compactRows=true}
   Button("Compact 235"){rowWidth=235;compactRows=true}
   Button("Compact 190"){rowWidth=190;compactRows=true}
  }
  Button(probe.editing ? "Done" : "Edit"){probe.editing.toggle()}.accessibilityIdentifier("edit")
  Text(probe.event).accessibilityIdentifier("event")
  Text("Selected: \(probe.selection)").accessibilityIdentifier("selection")
  ScrollView {
   VStack(spacing:12){
    RemoteNativeMixerRow(track:.init(id:id,name:"Normal track",mute:probe.muted,solo:probe.solo,instrumentIcon:icons ? "drums" : nil),project:id,song:nil,
     number:1,compact:compactRows,local:true,localShow:show,nativeContextMenu:true,showsInstrumentIcons:icons,editing:probe.editing,selected:probe.selection>0,
     select:{probe.selection+=1},selectionMenu:{probe.log("menu")},openPatch:{probe.log("patch")},openFX:{probe.log("fx")}){action,value in
      probe.log(action.rawValue);if action == .mute{probe.muted.toggle()};if action == .solo{probe.solo.toggle()}
    }.frame(width:rowWidth+(icons ? 40 : 0),height:compactRows ? 60 : 90).modifier(IpadTrackReorderModifier(show:show,track:id,enabled:probe.editing,controller:reordering)).modifier(IpadTrackAudioContextMenu(enabled:true,openPatch:{probe.log("context-patch")},addAudio:{probe.log("add-audio")},fx:{probe.log("context-fx")},group:probe.editing ? {probe.log("group")} : nil,edit:{probe.log("edit-track")},icon:{probe.log("track-icon")},duplicate:{probe.log("duplicate-track")},remove:{probe.log("delete-track")})).accessibilityIdentifier("normal-row").background(RowFrameProbe())
    RemoteNativeMixerRow(track:.init(id:click,name:"Click track"),project:id,song:nil,number:2,local:true,localShow:show,select:{probe.selection+=1}){action,_ in probe.log(action.rawValue)}.frame(width:450,height:90).accessibilityIdentifier("click-row")
    RemoteNativeMixerRow(track:.init(id:text,name:"Text track"),project:id,song:nil,number:3,local:true,localShow:show,select:{probe.selection+=1},addText:{probe.log("text")}){action,_ in probe.log(action.rawValue)}.frame(width:450,height:60)
    ForEach(4...5, id: \.self) { number in
     let target=UUID(uuidString:String(format:"00000000-0000-0000-0000-%012d",number))!
     RemoteNativeMixerRow(track:.init(id:target,name:"TP \(number-3)"),project:id,song:nil,number:number,local:nativeSpecialRows,localShow:show,nativeContextMenu:true,
      select:{probe.selection+=1},openPatch:{probe.log("tp-patch")},addText:{probe.log("tp-text")},
      addLyrics:{probe.log("tp-lyrics")}){action,_ in probe.log(action.rawValue)}.frame(width:229,height:66)
      .modifier(IpadTrackAudioContextMenu(enabled:nativeSpecialRows,openPatch:nil,addAudio:nil,addMedia:{probe.log("tp-media")}))
    }
    ForEach(0..<12){n in Text("Track \(n)").frame(width:450,height:90).background(Color.gray)}
   }
  }.frame(width:530,height:550)
 }.preferredColorScheme(.dark).environment(\.jarasNativePalette,true)
 }
}

struct NativeTunerTargets: ViewModifier { var show: ShowController?; func body(content: Content) -> some View { content } }
struct StepFixtureState {var playing=false;var subPlaying=false;var tempoNeedsRender:Bool?=nil;var bpm=120.0;var pitchSemitones:Int?=0;var pitchRegion:UUID?=UUID()}
struct RemoteStepFixture:View {
 @State private var state=StepFixtureState()
 let localShow: ShowController? = nil
 @State private var tempoStepRequest = UUID()
 @State private var tempoStepGate = LiveTempoEditGate()
 @State private var tempoStepPending=false
 @State private var pitchStepPending=false
 @State private var tempoRequests=0
 @State private var pitchRequests=0
 @State private var tempoRequested:Double?
 @State private var pitchRequested:Double?
 let local=true
 var body:some View {
  VStack{
   HStack{bpmControl;tunerControl}.frame(width:300)
   HStack{Text("Tempo requests: \(tempoRequests)").accessibilityIdentifier("tempo-requests");Text("Pitch requests: \(pitchRequests)").accessibilityIdentifier("pitch-requests")}
   Button("Apply values") {if let value=tempoRequested{state.bpm=value};if let value=pitchRequested{state.pitchSemitones=Int(value)}}
  }.onChange(of:state.bpm){_ in tempoStepPending=false}.onChange(of:state.pitchSemitones){_ in pitchStepPending=false}
 }
 private func action(_ command:DAWRemoteCommand.Action,target:UUID?=nil,value:Double){
  if command == .tempo{tempoRequests+=1;tempoRequested=value}else{pitchRequests+=1;pitchRequested=value}
 }
 // PRODUCTION_STEP_CONTROLS
}
