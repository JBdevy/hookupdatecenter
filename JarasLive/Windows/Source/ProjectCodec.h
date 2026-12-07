#pragma once
#include "Common.h"
namespace catlive {
class ProjectCodec {
  public:
    static jaras::Project decode(const var &json);
    static var encode(const jaras::Project &, const var &original = {});
    static var freezeSource(const jaras::Track &, const ID &renderID, const var &originalClips = {});
    static void unfreeze(jaras::Track &);
    static var read(const File &);
    static bool isMacMetadata(const File &);
    static var canonicalIDs(const var &);
    static void write(const File &, const var &, bool savingCurrentDocument = false);
    static void saveWithBackup(const File &, const var &, bool savingCurrentDocument = false);
    static MemoryBlock seal(const String &);
    static String unseal(const MemoryBlock &);
    static File mediaInput(const File &directory, const std::string &relative);
    static File resolveMedia(const File &directory, const std::string &relative, bool resolveExisting = true);
  private:
    static void writeDocument(const File &, const var &, bool savingCurrentDocument, bool backup);
};
} // namespace catlive
