#pragma once
#include "Localization.h"
#include "ModalSheet.h"
#include "Appearance.h"
#include "RegionVideoExport.h"
#include <mutex>
#include <thread>
namespace catlive {
// "Export Videos" from the setlist: asks for the sound and the images, then
// renders the region on a worker while the sheet shows the progress.
class RegionVideoExportPanel final : public Component, private Timer {
    struct Job {
        std::atomic<bool> cancel{false}, done{false};
        std::atomic<double> progress{0};
        std::mutex lock;
        String error;
        File output;
    };
    jaras::Project project;
    jaras::Song song;
    jaras::Part region;
    File media;
    bool images;
    ToggleButton original{localization::translate("Original video audio")}, regionAudio{localization::translate("Region audio")},
        silent{localization::translate("No audio")}, includeImages{localization::translate("Include images")};
    double fraction = 0;
    ProgressBar bar{fraction};
    Label status;
    TextButton close{localization::translate("Close")}, choose{localization::translate(String::fromUTF8("Choose folder…"))};
    std::unique_ptr<FileChooser> chooser;
    std::shared_ptr<Job> job;
    std::thread worker;

    bool running() const { return job && !job->done.load(); }
    RegionVideoAudio audio() const {
        return original.getToggleState() ? RegionVideoAudio::original
               : silent.getToggleState() ? RegionVideoAudio::none : RegionVideoAudio::region;
    }
    void layout() {
        const bool busy = running();
        for (auto *button : {&original, &regionAudio, &silent, &includeImages}) button->setEnabled(!busy);
        bar.setVisible(job != nullptr);
        choose.setEnabled(!busy);
        close.setButtonText(localization::translate(busy ? "Cancel" : "Close"));
    }
    void start(const File &folder) {
        if (running()) return;
        Appearance preferences;
        preferences.set({{"jaras.regionVideo.audio", int(audio())}, {"jaras.regionVideo.images", includeImages.getToggleState()}}, false);
        regionVideoExport::Options options;
        options.audio = audio();
        options.includeImages = !images || includeImages.getToggleState();
        const int resolution = int(preferences.value("jaras.video.resolution", 1080));
        options.height = resolution == 360 || resolution == 480 || resolution == 720 ? resolution : 1080;
        options.width = options.height == 360 ? 640 : options.height == 480 ? 854 : options.height == 720 ? 1280 : 1920;
        if (worker.joinable()) worker.join();
        job = std::make_shared<Job>();
        fraction = 0;
        status.setText({}, dontSendNotification);
        worker = std::thread([job = job, project = project, song = song, region = region, media = media, folder, options] {
            try {
                auto file = regionVideoExport::run(project, song, region, media, folder, options, job->cancel,
                                                   [job](double value) { job->progress.store(value); });
                const std::lock_guard<std::mutex> guard(job->lock);
                job->output = file;
            } catch (const std::exception &e) {
                const std::lock_guard<std::mutex> guard(job->lock);
                job->error = String::fromUTF8(e.what());
            }
            job->done.store(true);
        });
        ModalSheet::blockDismiss(*this, true);
        layout();
        startTimerHz(20);
    }
    void timerCallback() override {
        if (!job) return;
        fraction = job->progress.load();
        bar.repaint();
        if (!job->done.load()) return;
        stopTimer();
        if (worker.joinable()) worker.join();
        ModalSheet::blockDismiss(*this, false);
        const std::lock_guard<std::mutex> guard(job->lock);
        if (job->error.isNotEmpty()) {
            status.setColour(Label::textColourId, Colours::red);
            status.setText(job->cancel.load() ? localization::translate("Export canceled.") : job->error, dontSendNotification);
        } else {
            status.setColour(Label::textColourId, theme::green);
            status.setText(localization::translate("Export complete.") + "\n" + job->output.getFileName(), dontSendNotification);
            choose.setVisible(false);
        }
        layout();
    }

  public:
    RegionVideoExportPanel(jaras::Project projectCopy, jaras::Song songCopy, jaras::Part part, File mediaDirectory)
        : project(std::move(projectCopy)), song(std::move(songCopy)), region(std::move(part)), media(std::move(mediaDirectory)) {
        setComponentID("regionVideoExport");
        images = regionVideoExport::hasImages(song, region);
        const Appearance preferences;
        const int saved = int(preferences.value("jaras.regionVideo.audio", int(RegionVideoAudio::region)));
        for (auto *button : {&original, &regionAudio, &silent}) { addAndMakeVisible(*button); button->setRadioGroupId(1); }
        (saved == int(RegionVideoAudio::original) ? original : saved == int(RegionVideoAudio::none) ? silent : regionAudio)
            .setToggleState(true, dontSendNotification);
        includeImages.setToggleState(bool(preferences.value("jaras.regionVideo.images", true)), dontSendNotification);
        addChildComponent(includeImages);
        includeImages.setVisible(images);
        bar.setPercentageDisplay(true);
        addChildComponent(bar);
        status.setJustificationType(Justification::topLeft);
        status.setFont(theme::font(12));
        addAndMakeVisible(status);
        for (auto *button : {&close, &choose}) addAndMakeVisible(*button);
        choose.setColour(TextButton::buttonColourId, theme::green);
        choose.setColour(TextButton::textColourOffId, Colours::black);
        close.onClick = [this] {
            if (running()) job->cancel.store(true);
            else ModalSheet::dismiss(*this);
        };
        choose.onClick = [this] {
            chooser = std::make_unique<FileChooser>(localization::translate(String::fromUTF8("Choose folder…")), File(), "", true);
            const SafePointer<RegionVideoExportPanel> safe(this);
            chooser->launchAsync(FileBrowserComponent::openMode | FileBrowserComponent::canSelectDirectories,
                                 [safe](const FileChooser &picker) {
                                     if (safe && picker.getResult() != File()) safe->start(picker.getResult());
                                 });
        };
        layout();
    }
    ~RegionVideoExportPanel() override {
        stopTimer();
        if (job) job->cancel.store(true);
        if (worker.joinable()) worker.join();
    }
    void paint(Graphics &g) override {
        g.setColour(Colours::white);
        g.setFont(theme::semiboldFont(14));
        g.drawText(localization::translate("Export Videos"), 20, 14, getWidth() - 40, 22, Justification::centredLeft);
        g.setColour(theme::secondary);
        g.setFont(theme::font(12));
        g.drawText(text(region.name), 20, 36, getWidth() - 40, 18, Justification::centredLeft);
        g.setColour(Colours::white);
        g.drawFittedText(localization::translate("The video keeps the region length. The first track has priority and empty spaces stay black."),
                         20, 58, getWidth() - 40, 34, Justification::topLeft, 2, 1.f);
        g.setFont(theme::semiboldFont(12));
        g.drawText(localization::translate("Audio"), 20, 98, getWidth() - 40, 18, Justification::centredLeft);
    }
    void resized() override {
        int y = 120;
        for (auto *button : {&original, &regionAudio, &silent}) { button->setBounds(20, y, getWidth() - 40, 26); y += 28; }
        if (images) { includeImages.setBounds(20, y + 6, getWidth() - 40, 26); y += 34; }
        bar.setBounds(20, y + 8, getWidth() - 40, 18);
        status.setBounds(16, y + 30, getWidth() - 32, 40);
        close.setBounds(20, getHeight() - 49, 100, 30);
        choose.setBounds(getWidth() - 160, getHeight() - 49, 140, 30);
    }
};
}
