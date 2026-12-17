#include "ConfirmationPanel.h"
#include "Localization.h"
#include "AdvancedPanel.h"
#include "MediaCleanupPanel.h"
#include "ModalSheet.h"
#include "RecordingEncoding.h"
#include "TimelineBulkEditing.h"
#include "MarkerRegionConversion.h"
#include "ConversionReportPanel.h"
#include "PlaylistEditor.h"
#include "MP3Writer.h"
#include "MediaCleanup.h"
namespace catlive {
namespace {
const char *colourKeys[]{"jaras.setlist.allRegionsTextColor", "jaras.setlist.playlistTextColor",
                         "jaras.setlist.unifiedTextColor", "jaras.setlist.blockTextColor"};
constexpr uint32 colourDefaults[]{0xffffff, 0x00ff9a, 0xffeb3b, 0x69ed91};
} // namespace
void AdvancedPanel::updateMP3ConversionControl() {
    if (!mp3Button) return;
    mp3Button->setEnabled(!mp3Conversion && !session.busy && !session.isSaving() &&
        session.document.existsAsFile() && !session.audio.isRecording() && session.tempoInputAllowed());
    mp3Button->setButtonText(mp3Conversion
        ? String(mp3Conversion->completed.load())+"/"+String(mp3Conversion->total)
        : localization::translate("Convert to MP3 - 320 kbps"));
}
void AdvancedPanel::convertTimelineAudio() {
    if (mp3Conversion || session.busy || session.isSaving() || !session.tempoInputAllowed() ||
        !session.document.existsAsFile() || session.audio.isRecording() || jaras::projectSync::readOnly()) return;
    const auto document = session.document;
    const auto projectID = session.project().id;
    const auto revision = session.revision;
    std::set<std::string> paths;
    auto collect = [&](const auto &file) {
        if (!file || text(file->path).startsWith("Videos/")) return;
        if (File(text(file->path)).hasFileExtension("wav;wave;aif;aiff;aifc;m4a;aac;flac;ogg;oga;opus;caf;alac;wma"))
            paths.insert(file->path);
    };
    for (const auto &song : session.project().songs) for (const auto &track : song.tracks) {
        collect(track.audioFile);
        for (const auto &clip : track.clips) collect(clip.audioFile);
    }
    if (paths.empty()) {
        AlertWindow::showMessageBoxAsync(MessageBoxIconType::InfoIcon, "MP3", String::fromUTF8("Nenhum áudio para converter."));
        return;
    }
    auto state = std::make_shared<MP3Conversion>();
    state->total = (int)paths.size();
    mp3Conversion = state;
    updateMP3ConversionControl();
    auto safe = SafePointer<AdvancedPanel>(this);
    Thread::launch([safe, state, paths = std::move(paths), document, projectID, revision] {
        std::vector<File> outputs;
        String failure;
        std::map<std::string,jaras::AudioFile> replacements;
        try {
            const auto root = document.getParentDirectory();
            const auto stems = root.getChildFile("Stems");
            if (!mediaCleanup::plainPath(root, stems, true) || stems.createDirectory().failed())
                throw std::runtime_error("Não foi possível preparar a pasta Stems.");
            AudioFormatManager formats;
            registerAudioFormats(formats);
            for (const auto &path : paths) {
                const auto source = ProjectCodec::resolveMedia(root,path);
                try {
                    std::unique_ptr<AudioFormatReader> reader(formats.createReaderFor(source));
                    if (!reader || reader->numChannels<1 || reader->numChannels>2 || reader->lengthInSamples<=0)
                        throw std::runtime_error("É necessário um arquivo de áudio mono ou estéreo.");
                    const int channels = (int)reader->numChannels;
                    const int inputRate = roundToInt(reader->sampleRate);
                    const int outputRate = inputRate==32000 || inputRate==44100 ? inputRate : 48000;
                    TemporaryFile staging(stems.getChildFile("." + Uuid().toString() + ".mp3"));
                    const auto temp = staging.getFile();
                    {
                        MP3Writer writer(temp,outputRate,channels,320,inputRate);
                        AudioBuffer<float> pcm(channels,4096);
                        for (int64 start=0; start<reader->lengthInSamples;) {
                            const int count=(int)std::min<int64>(4096,reader->lengthInSamples-start);
                            if (!reader->read(&pcm,0,count,start,true,true)) throw std::runtime_error("Falha ao ler o áudio de origem.");
                            writer.write(pcm,count);
                            start+=count;
                        }
                        writer.finish();
                    }
                    {
                        std::unique_ptr<AudioFormatReader> check(formats.createReaderFor(temp));
                        if (!check || check->lengthInSamples<=0) throw std::runtime_error("Não foi possível ler o MP3 convertido.");
                    }
                    const auto output = stems.getNonexistentChildFile(source.getFileNameWithoutExtension(), ".mp3");
                    if (!MoveFileW(temp.getFullPathName().toWideCharPointer(), output.getFullPathName().toWideCharPointer()))
                        throw std::runtime_error("Não foi possível mover o MP3 convertido para Stems.");
                    outputs.push_back(output);
                    replacements.insert({path,jaras::AudioFile{utf8("Stems/"+output.getFileName())}});
                    ++state->completed;
                } catch (const std::exception &e) {
                    throw std::runtime_error(utf8(source.getFileName()+": "+String::fromUTF8(e.what())));
                }
            }
        } catch (const std::exception &e) { failure=String::fromUTF8(e.what()); }
        MessageManager::callAsync([safe, document, projectID, revision, outputs = std::move(outputs),
                                  replacements = std::move(replacements), failure = std::move(failure)]() mutable {
            bool applied = false;
            if (safe) {
                auto &session = safe->session;
                try {
                    if (failure.isNotEmpty()) throw std::runtime_error(utf8(failure));
                    if (session.project().id!=projectID || session.document!=document || session.revision!=revision || session.busy ||
                            session.isSaving() || !session.tempoInputAllowed() || session.audio.isRecording() || jaras::projectSync::readOnly())
                        throw std::runtime_error("O projeto mudou durante a conversão. Tente novamente.");
                    session.edit([&](jaras::Project &project) {
                        const auto replace = [&](std::optional<jaras::AudioFile> &file) {
                            if (!file) return false;
                            const auto converted=replacements.find(file->path);
                            if (converted==replacements.end()) return false;
                            file=converted->second;
                            return true;
                        };
                        for (auto &song:project.songs) for (auto &track:song.tracks) {
                            const bool trackConverted=replace(track.audioFile);
                            for (auto &clip:track.clips) {
                                if (clip.audioFile ? replace(clip.audioFile) : trackConverted) {
                                    clip.waveform.clear();
                                    clip.waveformChannels.clear();
                                }
                            }
                        }
                    });
                    applied = true;
                    session.saveAsync(document,[safe](String message) {
                        if (!safe) return;
                        if (message.isNotEmpty()) { if (safe->error) safe->error(message); }
                        else AlertWindow::showMessageBoxAsync(MessageBoxIconType::InfoIcon, "MP3", String::fromUTF8("Áudio da timeline convertido para MP3."));
                    });
                } catch (const std::exception &e) { if (safe->error) safe->error(String::fromUTF8(e.what())); }
                safe->mp3Conversion.reset();
                safe->updateMP3ConversionControl();
            }
            if (!applied) Thread::launch([outputs = std::move(outputs)] { for (const auto &file : outputs) file.deleteFile(); });
        });
    });
}

AdvancedPanel::AdvancedPanel(Appearance &settings, Session &value, std::function<void(String)> fail, Presentation mode)
    : presentation(mode), appearance(settings), session(value), error(std::move(fail)) {
    if (mode == Presentation::keyboard) {
        setName("Keyboard");
        addAndMakeVisible(page);
        select(6);
        return;
    }
    setName("Advanced");
    timerCallback();startTimerHz(4);
    setWantsKeyboardFocus(true);
    const StringArray names{"TimeProject", "Timeline", "Record", "Re-render", "Video", "Setlist",
                            "Keyboard", "Pads", "Track Mixer", "Hoz Mixer"};
    for (int i = 0; i < names.size(); ++i) {
        auto *tab = tabs.add(new TextButton(names[i]));
        addAndMakeVisible(tab);
        tab->setName(names[i]);
        tab->setComponentID("advancedTab" + String(i));
        tab->getProperties().set("flat", true);
        tab->getProperties().set("plain", true);
        tab->getProperties().set("fontSize", 13);
        tab->setColour(TextButton::buttonOnColourId, theme::green.withAlpha(.15f));
        tab->setColour(TextButton::textColourOnId, Colours::white);
        const char *icons[]{"tabs.metronome", "square.grid.3x3", "tabs.record", "tabs.waveform", "video",
                            "list.bullet.indent", "pianokeys", "square.grid.3x2.fill", "slider.horizontal.3", "slider.vertical.3"};
        tab->getProperties().set("leadingIcon", icons[i]);
        tab->onClick = [this, i] { select(i); };
    }
    addAndMakeVisible(viewport);
    viewport.setViewedComponent(&page, false);
    viewport.setScrollBarsShown(true, true);
    viewport.setScrollBarThickness(8);
    addAndMakeVisible(apply);
    apply.getProperties().set("flat", true);
    apply.getProperties().set("fontSize", 13.f);
    apply.setColour(TextButton::buttonColourId, Colour(0xff60b746));
    apply.onClick = [this] { applyTiming(); };
    select(0);
}
void AdvancedPanel::save(const String &key, var value) {
    auto result = appearance.set(key, std::move(value));
    if (result.failed())
        error(result.getErrorMessage());
    else if (key == "jaras.timeline.stackedStems" || key == "jaras.timeline.crossfadeOverlaps")
        session.refreshStemPreferences();
    else if (key == "jaras.video.noAudio")
        session.refreshProjectionAudio();
}
Label &AdvancedPanel::label(const String &name, int x, int y, int width, int height, bool bold) {
    auto *field = new Label();
    fields.add(field);
    page.addAndMakeVisible(field);
    field->setText(name, dontSendNotification);
    field->setFont(theme::font(bold ? 16.f : 13.f, bold));
    field->setBounds(x, y, width, height);
    return *field;
}
ComboBox &AdvancedPanel::choice(const String &name, const StringArray &items, int current, int x,
                                int y, int width, std::function<void(int)> changed) {
    auto *field = new ComboBox();
    fields.add(field);
    page.addAndMakeVisible(field);
    field->setName(name);
    field->addItemList(items, 1);
    field->setSelectedId(current, dontSendNotification);
    field->setBounds(x, y, width, 24);
    field->onChange = [field, changed] { changed(field->getSelectedId()); };
    return *field;
}
ToggleButton &AdvancedPanel::toggle(const String &name, const String &key, bool fallback, int y) {
    auto *field = new ToggleButton(name);
    fields.add(field);
    page.addAndMakeVisible(field);
    field->setBounds(18, y, 550, 26);
    field->setToggleState((bool)appearance.value(key, fallback), dontSendNotification);
    field->onClick = [this, field, key] { save(key, field->getToggleState()); };
    return *field;
}
void AdvancedPanel::colourRow(const String &name, const String &key, uint32 initial, int y,
                              bool reset) {
    const int swatchX = presentation == Presentation::keyboard ? 274 : reset ? 440 : 560;
    label(name, 18, y, swatchX - 26);
    auto *swatch = new TextButton();
    fields.add(swatch);
    page.addAndMakeVisible(swatch);
    swatch->setName(name);
    swatch->setComponentID(key);
    swatch->setBounds(swatchX, y + 2, 44, 22);
    swatch->setColour(TextButton::buttonColourId, appearance.colour(key, initial));
    auto safe = SafePointer<AdvancedPanel>(this);
    auto button = SafePointer<TextButton>(swatch);
    swatch->onClick = [safe, button, key, initial] {
        if (!safe || !button)
            return;
        auto holder=std::make_shared<SafePointer<RegionEditor>>();
        auto dismiss=[holder]{if(*holder)if(auto *callout=(*holder)->findParentComponentOfClass<CallOutBox>())callout->dismiss();};
        const auto original=safe->appearance.colour(key,initial).getARGB()&0xffffffu;
        auto editor=std::make_unique<RegionEditor>("",original,false,
            [safe,button,key,dismiss](String,unsigned colour,bool){
                if(safe&&button){safe->appearance.clearPreview(key);safe->save(key,(int)colour);button->setColour(TextButton::buttonColourId,Colour(0xff000000u|colour));}
                dismiss();
            },dismiss,false,false);
        *holder=editor.get();editor->setName(button->getName());editor->setSize(336,340);
        editor->previewColour=[safe,button,key](unsigned colour){
            if(safe&&button){safe->appearance.preview(key,(int)colour);button->setColour(TextButton::buttonColourId,Colour(0xff000000u|colour));}
        };
        editor->finishPreview = [safe,button,key,initial] {
            if (!safe) return;
            safe->appearance.clearPreview(key);
            if (button) button->setColour(TextButton::buttonColourId, safe->appearance.colour(key, initial));
        };
        localization::panel(*editor);
        CallOutBox::launchAsynchronously(std::move(editor),button->getScreenBounds(),nullptr);
    };
    if (reset) {
        auto *resetButton = new TextButton("Restaurar");
        fields.add(resetButton);
        page.addAndMakeVisible(resetButton);
        resetButton->setBounds(496, y + 1, 88, 24);
        resetButton->onClick = [safe, button, key, initial] {
            if (!safe || !button)
                return;
            safe->save(key, theme::isTimelineThemeColour(key) ? -1 : (int)initial);
            button->setColour(TextButton::buttonColourId, safe->appearance.colour(key, initial));
        };
    }
}
void AdvancedPanel::select(int index) {
    selected = index;
    fields.clear();
    bpm = beats = unit = nullptr;
    timebase = nullptr;
    for (int i = 0; i < tabs.size(); ++i)
        tabs[i]->setToggleState(i == index, dontSendNotification);
    if (presentation == Presentation::advanced) label(tabs[index]->getButtonText(), 18, 16, 560, 28, true);
    contentHeight = 300;
    if (index == 0) {
        label("BPM:", 18, 58, 42);
        label(localization::translate("Compasso"), 136, 58, 78);
        label("/", 246, 58, 14);
        auto edit = [this](String name, String initial, int x, int width) {
            auto *e = new TextEditor();
            fields.add(e);
            page.addAndMakeVisible(e);
            e->setName(name);
            e->setFont(theme::font(13));
            e->setText(initial);
            e->setJustification(Justification::centred);
            e->setIndents(0, 0);
            e->setBorder(BorderSize<int>(2));
            e->setBounds(x, 59, width, 24);
            e->onReturnKey = [this] { applyTiming(); };
            return e;
        };
        const auto *song = session.song();
        bpm = edit("BPM", String(song ? song->bpm : 120), 62, 60);
        beats = edit("Compasso", String(song ? song->beatsPerBar : 4), 214, 34);
        unit = edit("Unidade", String(song ? song->beatUnit : 4), 260, 34);
        const auto settings = song ? song->timeSettings.value_or(jaras::ProjectTimeSettings{})
                                   : jaras::ProjectTimeSettings{};
        label(localization::translate("Projeto timebase"), 18, 104, 230);
        timebase = &choice("Projeto timebase", {"Grid Livre", "Grid Relativo"},
                           settings.timebase == jaras::ProjectTimebase::relative ? 2 : 1, 306, 105,
                           160, [](int) {});
    } else if (index == 1) {
        label("Gridline", 18, 58, 300);
        choice("Gridline", {"Ativado", "Desativado"}, appearance.gridlines() ? 1 : 2, 436, 59, 148,
               [this](int id) { save("jaras.timeline.gridlines", id == 1); });
        label("Continuous scroll", 18, 98, 300);
        choice("Continuous scroll", {localization::translate("Enabled"), localization::translate("Disabled")}, appearance.continuousScroll() ? 1 : 2, 436, 99, 148,
               [this](int id) { save("jaras.timeline.continuousScroll", id == 1); });
        label(String::fromUTF8("Inverter cores dos itens com waveform"),18,138,410);
        auto &waveformColors = choice(String::fromUTF8("Inverter cores dos itens com waveform"), {"Default", "Inverted"},
            appearance.invertWaveformColors()?2:1,436,139,148,
            [this](int id){save("jaras.timeline.invertWaveformColors",id==2);});
        waveformColors.getProperties().set("preserveNames", true);
        label("Stem organization in the grid", 18, 178, 407);
        choice("stemOrganization", {"Crossfader", "Separate"}, appearance.stackedStems() ? 1 : 2, 436, 179, 148,
               [this](int id) { save("jaras.timeline.stackedStems", id == 1); });
        label("Crossfade overlapping items", 18, 218, 407);
        choice("crossfadeOverlaps", {localization::translate("Enabled"), localization::translate("Disabled")},
               appearance.crossfadeOverlaps() ? 1 : 2, 436, 219, 148,
               [this](int id) { save("jaras.timeline.crossfadeOverlaps", id == 1); });
        const StringArray names{String::fromUTF8("Fundo da timeline"),
                                "Vertical grid color", "Horizontal grid color",
                                String::fromUTF8("Cor do cursor de reprodução"),
                                String::fromUTF8("Cor do cursor de edição")};
        const char *keys[]{theme::timelineBackgroundKey, theme::timelineVerticalGridKey, theme::timelineHorizontalGridKey,
                           "jaras.timeline.playCursor", "jaras.timeline.editCursor"};
        const uint32 defaults[]{theme::timelineBackgroundRGB, theme::timelinePrimaryGridRGB, theme::timelineHorizontalGridRGB,
                                theme::timelinePlayCursorRGB, theme::timelineEditCursorRGB};
        for (int i = 0; i < names.size(); ++i)
            colourRow(names[i], keys[i], defaults[i], 258 + i * 40, true);
        label({}, 18, 450, 566, 1).setColour(Label::backgroundColourId, theme::line);
        label(String::fromUTF8("Converter marcadores em regiões"),18,465,470);
        auto *convert = new QuietButton("Converter");fields.add(convert);page.addAndMakeVisible(convert);
        convert->setBounds(494,465,90,26);convert->setComponentID("timelineConvertMarkers");
        convert->onClick=[this]{
            if(!session.song())return;
            try {
                const auto songID=session.song()->id;
                const auto result=markerRegions::plan(*session.song());
                if(!result.plans.empty())session.edit([&](auto &project){markerRegions::apply(project,songID,result);});
                grabKeyboardFocus();
                Component *host=this;
                if(auto *sheet=findParentComponentOfClass<ModalSheet>())if(sheet->getParentComponent())host=sheet->getParentComponent();
                ModalSheet::open(*host,String::fromUTF8("Conversão de marcadores"),std::make_unique<ConversionReportPanel>(result.message()),580,380);
            } catch(const std::exception &e){if(error)error(String::fromUTF8(e.what()));}
        };
        const StringArray deletionTitles{String::fromUTF8("Deletar todos os marcadores de tempo"),String::fromUTF8("Deletar todas as regiões"),String::fromUTF8("Deletar todos os marcadores")};
        for(int i=0;i<3;++i) {
            const auto kind=static_cast<timelineBulk::Kind>(i);
            label(deletionTitles[i],18,503+i*40,470);
            auto *button=new QuietButton("Deletar");fields.add(button);page.addAndMakeVisible(button);
            button->setBounds(504,503+i*40,80,26);button->setComponentID("timelineDelete"+String(i));
            button->setEnabled(session.song()!=nullptr && !session.busy && !session.audio.isRecording());
            button->onClick=[this,kind,title=deletionTitles[i]] {
                if(!session.song())return;
                const auto projectID=session.project().id,songID=session.song()->id;
                const auto message=kind==timelineBulk::Kind::regions
                    ? String::fromUTF8("Deletar todas as regiões desta timeline, incluindo as unificadas? Os itens de áudio, MIDI e vídeo serão mantidos. Você pode desfazer com Ctrl+Z.")
                    : kind==timelineBulk::Kind::tempo ? String::fromUTF8("Deletar todos os marcadores de tempo desta timeline? Você pode desfazer com Ctrl+Z.")
                    : String::fromUTF8("Deletar todos os marcadores comuns desta timeline? Os marcadores de tempo e das regiões unificadas serão mantidos. Você pode desfazer com Ctrl+Z.");
                const SafePointer<AdvancedPanel> safe(this);
                ConfirmationPanel::show(MessageBoxIconType::QuestionIcon,title,message,"Deletar","Cancelar",this,
                    ModalCallbackFunction::create([safe,kind,projectID,songID](int result) {
                        if(safe)safe->grabKeyboardFocus();
                        if(!safe || result!=1 || safe->session.project().id!=projectID || !safe->session.song() || safe->session.song()->id!=songID)return;
                        try {safe->session.editTimeline([&](auto &project){timelineBulk::erase(project,songID,kind);},kind==timelineBulk::Kind::tempo);}
                        catch(const std::exception &e){if(safe->error)safe->error(String::fromUTF8(e.what()));}
                    }));
            };
        }
        label({}, 18, 625, 566, 1).setColour(Label::backgroundColourId, theme::line);
        label("Clean up files deleted from the timeline", 18, 650, 470);
        auto *cleanup = new TextButton("Excluir");
        fields.add(cleanup);
        page.addAndMakeVisible(cleanup);
        cleanup->setBounds(504, 650, 80, 26);
        cleanup->getProperties().set("flat", true);
        cleanup->onClick = [this] {
            Component *host = this;
            if (auto *sheet = findParentComponentOfClass<ModalSheet>())
                if (sheet->getParentComponent())
                    host = sheet->getParentComponent();
            ModalSheet::open(*host, String::fromUTF8("Limpar arquivos removidos da timeline"),
                             std::make_unique<MediaCleanupPanel>(session), 480, 300);
        };
        auto *mp3 = new QuietButton(localization::translate("Convert to MP3 - 320 kbps"));
        fields.add(mp3);page.addAndMakeVisible(mp3);
        mp3->setBounds(314,698,270,28);
        mp3->setComponentID("timelineConvertAudioMP3Max");
        mp3Button=mp3;
        contentHeight=744;
        mp3->onClick=[this] {
            const auto safe=SafePointer<AdvancedPanel>(this);
            ConfirmationPanel::show(MessageBoxIconType::QuestionIcon,localization::translate("Convert to MP3 - 320 kbps"),
                String::fromUTF8("Converter o áudio da timeline para MP3 a 320 kbps. Os arquivos originais e os MP3 existentes serão preservados."),
                "Converter","Cancelar",this,ModalCallbackFunction::create([safe](int answer) {
                    if (safe && answer==1) safe->convertTimelineAudio();
                }));
        };
        updateMP3ConversionControl();
    } else if (index == 2 || index == 3) {
        const String prefix = String("jaras.media.") + (index == 2 ? "record." : "rerender.");
        const auto format = appearance.value(prefix + "format", "WAV").toString();
        const bool mp3 = index == 2 && format == "MP3";
        label(localization::translate("Formato"), 18, 58, 88);
        choice("Formato", index == 2 ? StringArray{"WAV", "AIFF", "MP3"} : StringArray{"WAV", "AIFF"},
               mp3 ? 3 : format == "AIFF" ? 2 : 1, 114, 59, 110,
               [this, prefix, index](int id) {
                   save(prefix + "format", id == 3 && index == 2 ? "MP3" : id == 2 ? "AIFF" : "WAV");
                   const SafePointer<AdvancedPanel> safe(this);
                   MessageManager::callAsync([safe, index] {
                       if (safe && safe->selected == index) safe->select(index);
                   });
               });
        if (mp3) {
            const int bitrate = recordingEncoding::normalizedBitrate((int)appearance.value(prefix + "bitrate", 320));
            int selectedRate = 6;
            StringArray rates;
            for (size_t i = 0; i < recordingEncoding::mp3Bitrates.size(); ++i) {
                rates.add(String(recordingEncoding::mp3Bitrates[i]) + " kbps");
                if (recordingEncoding::mp3Bitrates[i] == bitrate) selectedRate = (int)i + 1;
            }
            choice("Taxa de bits", rates, selectedRate, 248, 59, 180, [this, prefix](int id) {
                if (id >= 1 && id <= (int)recordingEncoding::mp3Bitrates.size())
                    save(prefix + "bitrate", recordingEncoding::mp3Bitrates[(size_t)id - 1]);
            });
        } else {
            const int bits = (int)appearance.value(prefix + "bits", 24);
            choice("Profundidade", {"PCM de 16 bits", "PCM de 24 bits", "PCM de 32 bits"},
                   bits == 16 ? 1 : bits == 32 ? 3 : 2, 248, 59, 180, [this, prefix](int id) {
                       save(prefix + "bits", id == 1 ? 16 : id == 3 ? 32 : 24);
                   });
        }
        if (index == 2) toggle(localization::english ? "Stop playback when disarming REC"
            : String::fromUTF8("Parar reprodução ao desarmar REC"), "jaras.record.stopPlaybackOnDisarm", false, 101);
        if (index == 2) toggle(localization::english ? "Count-in" : String::fromUTF8("Pré-Contagem"),
            "jaras.record.countIn", true, 137);
    } else if (index == 4) {
        toggle("Stretch", "jaras.video.stretch", false, 56);
        label(String::fromUTF8("Resolução"), 18, 96, 104);
        const int resolution = (int)appearance.value("jaras.video.resolution", 1080);
        choice(String::fromUTF8("Resolução"),
               {String::fromUTF8("640 × 360"), String::fromUTF8("854 × 480"),
                String::fromUTF8("1280 × 720"), String::fromUTF8("1920 × 1080")},
               resolution == 360   ? 1
               : resolution == 480 ? 2
               : resolution == 720 ? 3
                                   : 4,
               126, 97, 160, [this](int id) {
                   const int sizes[]{360, 480, 720, 1080};
                   save("jaras.video.resolution", sizes[id - 1]);
               });
        toggle("Preto e branco", "jaras.video.grayscale", false, 136);
        toggle(String::fromUTF8("Sem áudio"), "jaras.video.noAudio", true, 172);
    } else if (index == 5) {
        constexpr int labelX = 18, pickerX = 426, pickerWidth = 178;
        constexpr int labelWidth = pickerX - labelX - 12;
        label(localization::translate("Setlist mode"), labelX, 58, labelWidth);
        auto &density = choice("Setlist mode", {"Normal", "Compact"}, appearance.setlistRegionHeight() == 24 ? 2 : 1,
                               pickerX, 59, pickerWidth, [this](int id) { save("jaras.setlist.mode", id == 2 ? "compact" : "normal"); });
        density.setComponentID("jaras.setlist.mode");
        density.getProperties().set("preserveNames", true);
        label(localization::translate("Modo ID do Setlist"), labelX, 100, labelWidth);
        choice("Setlist ID mode", {"ID da playlist", String::fromUTF8("ID da região")},
               appearance.regionIDs() ? 2 : 1, pickerX, 101, pickerWidth,
               [this](int id) { save("jaras.setlist.idMode", id == 2 ? "region" : "playlist"); });
        label(localization::translate("Fonte do Setlist"), labelX, 140, labelWidth);
        choice("Setlist font",
               {String::fromUTF8("Padrão"), "Negrito", String::fromUTF8("Negrito itálico"),
                "Inter ExtraBold", "Inter Black", "Archivo Black", "Bungee"},
               appearance.fontStyle() + 1, pickerX, 141, pickerWidth,
               [this](int id) { save("jaras.setlist.fontStyle", id - 1); });
        const StringArray names{String::fromUTF8("Letras das músicas em All Regions"),
                                String::fromUTF8("Letras das músicas nas playlists"),
                                String::fromUTF8("Letras das músicas dentro das gavetas"),
                                "Block text color"};
        constexpr int firstColourY = 182, rowSpacing = 40, playlistColourY = firstColourY + rowSpacing;
        for (int i = 0; i < names.size(); ++i)
            colourRow(localization::translate(names[i]), colourKeys[i], colourDefaults[i], firstColourY + i * rowSpacing);
        auto &followBlock = toggle(localization::english ? "Follow block" : "Seguir bloco",
                                   "jaras.setlist.followBlockColor", false, playlistColourY);
        followBlock.setBounds(pickerX, playlistColourY, 120, 26);
        followBlock.setComponentID("jaras.setlist.followBlockColor");
        contentHeight = firstColourY + names.size() * rowSpacing;
    }
    if (index == 6) {
        const bool compact = presentation == Presentation::keyboard;
        const int x = compact ? 194 : 330, width = compact ? 124 : 190, y = compact ? 96 : 58;
        if (compact) {
            colourRow("White key highlight", "jaras.keyboard.whiteColor", 0x54ff93, 12);
            colourRow("Black key highlight", "jaras.keyboard.blackColor", 0x54ff93, 54);
        }
        label("Keyboard style", 18, y, x-28);
        auto &style = choice("Keyboard style", {"Default", "Black"}, appearance.value("jaras.keyboard.style", "default").toString()=="black" ? 2 : 1,
            x, y+1, width, [this](int id) { save("jaras.keyboard.style", id==2 ? "black" : "default"); });
        style.setComponentID("jaras.keyboard.style");
        style.getProperties().set("preserveNames", true);
        label("MIDI channel", 18, y+46, x-28);
        StringArray channels{"Omni"}; for (int i=1;i<=16;++i) channels.add(String(i));
        auto &channel = choice("MIDI channel", channels, jlimit(0,16,(int)appearance.value("jaras.keyboard.channel",0))+1,
            x, y+47, width, [this](int id) { save("jaras.keyboard.channel", id-1); });
        channel.setComponentID("jaras.keyboard.channel");
    }
    if (index == 8 || index == 9) {
        const String key = index == 8 ? theme::trackMixerStyleKey : theme::hozMixerStyleKey;
        label("Track style", 18, 58, 280);
        auto &style = choice("Track style", {"Default", localization::translate("Stripe only")},
            appearance.mixerStripeOnly(key) ? 2 : 1, 330, 59, 190,
            [this,key](int id) { save(key, id == 2 ? "stripeOnly" : "default"); });
        style.getProperties().set("preserveNames", true);
    }
    if(index==7){
        label(String::fromUTF8("Exporte os 6 presets, cores, volumes, Gate, MIDI e áudios em .zipfx."),18,58,560);
        label(String::fromUTF8("Importar substitui os presets atuais e guarda a configuração anterior."),18,90,560);
        for(int n=0;n<2;++n){auto *button=new TextButton(n?"Import Presets":"Export Preset");fields.add(button);page.addAndMakeVisible(button);
            button->setBounds(18+n*185,140,170,32);button->onClick=[this,n]{if(transferPads)transferPads(n==1);};}
    }
    apply.setVisible(selected == 0);
    localization::panel(*this);
    viewport.setViewPosition(0, 0);
    resized();
    repaint();
}
void AdvancedPanel::applyTiming() {
    if (selected != 0 || !bpm)
        return;
    const double value = bpm->getText().replaceCharacter(',', '.').getDoubleValue();
    const int numerator = beats->getText().getIntValue(),
              denominator = unit->getText().getIntValue();
    if (!std::isfinite(value) || value < 60 || value > 600) {
        error("Informe um BPM entre 60 e 600.");
        bpm->grabKeyboardFocus();
        return;
    }
    if (numerator < 1 || numerator > 32 || denominator < 1 || denominator > 64 ||
        (denominator & (denominator - 1))) {
        error(String::fromUTF8("Compasso inválido."));
        return;
    }
    auto settings = session.song()
                        ? session.song()->timeSettings.value_or(jaras::ProjectTimeSettings{})
                        : jaras::ProjectTimeSettings{};
    settings.timebase = timebase->getSelectedId() == 2 ? jaras::ProjectTimebase::relative
                                                       : jaras::ProjectTimebase::free;
    settings.affectsAutomationLength = true;
    try {
        session.configureTiming(value, numerator, denominator, settings);
        ModalSheet::dismiss(*this);
    } catch (const std::exception &e) {
        error(String::fromUTF8(e.what()));
    }
}
void AdvancedPanel::paint(Graphics &g) {
    g.setColour(theme::background);
    g.fillRoundedRectangle(getLocalBounds().toFloat(), 16);
    if (presentation == Presentation::keyboard) return;
    g.setColour(theme::panel);
    g.fillRect(0, 0, 136, getHeight() - 52);
    g.setColour(theme::line);
    g.drawVerticalLine(136, 0, (float)getHeight() - 52);
    g.drawHorizontalLine(getHeight() - 52, 0, (float)getWidth());
}
void AdvancedPanel::resized() {
    if (presentation == Presentation::keyboard) { page.setBounds(getLocalBounds()); return; }
    const int tabStep = jlimit(32, 42, (getHeight() - 72) / tabs.size());
    for (int i = 0; i < tabs.size(); ++i)
        tabs[i]->setBounds(10, 10 + i * tabStep, 116, tabStep - 6);
    viewport.setBounds(137, 0, getWidth() - 137, getHeight() - 52);
    page.setSize(std::max(610, viewport.getWidth() - 8), contentHeight);
    apply.setBounds(getWidth() - 82, getHeight() - 38, 66, 24);
}
} // namespace catlive
