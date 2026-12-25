// NameBlocks — Unicode block + character-name lookup from the plugin's
// UnicodeBlocks.csv and UnicodeData.ini (same data files as the Windows
// plugin). Ported from src/NameBlocks.{h,cpp}; the Win32 profile-string
// lookup is replaced by a one-time parse into a map.
#pragma once

#include <map>
#include <string>
#include <vector>

class NameBlocks {
public:
    // dir = the plugin's install folder (holds the two data files).
    void init(const std::string &dir);
    std::string findBlock(int codepoint) const;
    // Same output contract as Windows: block name (or "N/A") and the
    // centered-padded character name.
    void getUnicodeBlockAndName(int codepoint, std::string &block,
                                std::string &name) const;

private:
    struct Block {
        int begin = 0;
        int end = 0;
        std::string name;
    };
    std::vector<Block> blocks_;
    // section -> (lower-hex codepoint key -> name)
    std::map<std::string, std::map<std::string, std::string>> names_;
};
