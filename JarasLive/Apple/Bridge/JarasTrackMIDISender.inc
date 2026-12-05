// CoreMIDI driver calls and note scheduling run on one serial queue. Tracks that
// share a destination also share its outstanding-note accounting.
#import "CatMIDISequenceBridge.h"
#include "../../Core/MIDI/DeviceNoteState.hpp"
#include <map>
namespace {
dispatch_queue_t trackMIDIQueue() {
    static dispatch_queue_t queue = dispatch_queue_create("CatLive.track-midi-output",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    return queue;
}
struct TrackMIDIPorts {
    MIDIClientRef client = 0;
    MIDIPortRef port = 0;
    std::map<MIDIEndpointRef, jaras::DeviceNoteState> devices;
    bool open() {
        if (!client && MIDIClientCreate(CFSTR("CatLive Track MIDI"), nullptr, nullptr, &client) != noErr) return false;
        if (!port && MIDIOutputPortCreate(client, CFSTR("Track Output"), &port) != noErr) return false;
        return true;
    }
    void send(MIDIEndpointRef endpoint, UInt8 status, UInt8 a, UInt8 b) {
        MIDIPacketList list;
        auto* packet = MIDIPacketListInit(&list);
        const UInt8 bytes[]{status,a,b};
        const int size = ((status & 0xf0) == 0xc0 || (status & 0xf0) == 0xd0) ? 2 : 3;
        if (MIDIPacketListAdd(&list, sizeof(list), packet, 0, size, bytes)) MIDISend(port, endpoint, &list);
    }
    void message(MIDIEndpointRef endpoint, uint64_t source, UInt8 status, UInt8 a, UInt8 b) {
        if (endpoint) devices[endpoint].message(source, status, a, b, [&](auto s, auto x, auto y){ send(endpoint,s,x,y); });
    }
    void release(MIDIEndpointRef endpoint, uint64_t source) {
        auto it = devices.find(endpoint);
        if (it == devices.end()) return;
        it->second.release(source, [&](auto s, auto x, auto y){ send(endpoint,s,x,y); });
        if (it->second.empty()) devices.erase(it);
    }
};
TrackMIDIPorts& trackMIDIPorts() { static TrackMIDIPorts ports; return ports; }
}
@implementation JarasTrackMIDISender {
    std::unique_ptr<CatMIDISequence> _notes;
    dispatch_source_t _timer;
    MIDIEndpointRef _endpoint;
    int _outputChannel;
    uint64_t _source;
    bool _playing[2];
    double _next;
}
- (instancetype)init {
    if ((self = [super init])) {
        static std::atomic<uint64_t> serial{0};
        _source = serial.fetch_add(2) + 2;
        _notes = std::make_unique<CatMIDISequence>();
    }
    return self;
}
- (void)dealloc {
    if (_timer) dispatch_source_cancel(_timer);
    auto endpoint = _endpoint; auto source = _source;
    dispatch_async(trackMIDIQueue(), ^{ trackMIDIPorts().release(endpoint,source); trackMIDIPorts().release(endpoint,source+1); });
}
- (void)setDestinationID:(int32_t)identifier channel:(int)channel {
    dispatch_async(trackMIDIQueue(), ^{
        MIDIObjectRef object = 0; MIDIObjectType type = kMIDIObjectType_Other;
        if (!identifier || MIDIObjectFindByUniqueID(identifier,&object,&type) != noErr ||
            type != kMIDIObjectType_Destination || !trackMIDIPorts().open()) object = 0;
        if (self->_endpoint == object && self->_outputChannel == channel) return;
        trackMIDIPorts().release(self->_endpoint,self->_source);
        trackMIDIPorts().release(self->_endpoint,self->_source+1);
        self->_endpoint = object;
        self->_outputChannel = channel;
        self->_next = 0;
    });
}
- (void)setNotes:(NSArray<NSDictionary*>*)notes {
    dispatch_async(trackMIDIQueue(), ^{ self->_notes->setNotes(catMIDINotes(notes), true); });
}
- (void)pump {
    const double now = [AVAudioTime secondsForHostTime:mach_absolute_time()];
    constexpr double rate = 48000.;
    if (_next <= 0 || now - _next > .035) _next = now - .002;
    const auto count = std::max(0, int(std::floor((now - _next)*rate)));
    if (!count) return;
    _notes->render(_next,rate,unsigned(count));
    _next += count/rate;
    for (unsigned i=0; i<_notes->count; ++i) {
        const auto& e = _notes->events[i];
        trackMIDIPorts().message(_endpoint,_source,jaras::routedMIDIStatus(e.status, _outputChannel),e.pitch,e.velocity);
    }
}
- (void)setHead:(int)head position:(double)position clock:(double)clock running:(BOOL)running loopStart:(double)start loopEnd:(double)end {
    if (head < 0 || head > 1) return;
    dispatch_async(trackMIDIQueue(), ^{
        self->_notes->configure(head, position, clock, running, start, end);
        self->_playing[head] = running;
        if (self->_playing[0] || self->_playing[1]) {
            if (!self->_timer) {
                self->_next = 0;
                self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, trackMIDIQueue());
                __weak JarasTrackMIDISender* weakSelf = self;
                dispatch_source_set_event_handler(self->_timer, ^{ [weakSelf pump]; });
                dispatch_source_set_timer(self->_timer, DISPATCH_TIME_NOW, 2*NSEC_PER_MSEC, NSEC_PER_MSEC/4);
                dispatch_resume(self->_timer);
            }
        } else if (self->_timer) {
            dispatch_source_cancel(self->_timer); self->_timer = nil;
            self->_notes->render(clock,48000,1); // clear both heads' chase state
            trackMIDIPorts().release(self->_endpoint,self->_source);
        }
    });
}
- (void)sendStatus:(uint8_t)status data1:(uint8_t)a data2:(uint8_t)b {
    if (status < 0x80 || status >= 0xf0) return;
    dispatch_async(trackMIDIQueue(), ^{ trackMIDIPorts().message(self->_endpoint,self->_source+1,jaras::routedMIDIStatus(status, self->_outputChannel),a,b); });
}
- (void)releaseLive {
    dispatch_async(trackMIDIQueue(), ^{ trackMIDIPorts().release(self->_endpoint,self->_source+1); });
}
@end
