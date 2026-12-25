// GotoLineColPlugin.mm — "Goto Line, Column" for Nextpad++, macOS.
// Original Windows plugin by shriprem (GPL-3,
// https://github.com/shriprem/GotoLineCol, upstream v2.4.5.1).
//
// Navigate to a line + COLUMN where the column is counted in bytes or in
// characters (tab-expanded), for fixed-width data work; shows byte value,
// UTF-8 byte sequence, Unicode code point/block/name at the cursor; honors
// -n/-c/-pluginMessage=GLC… command-line options.
//
// Parity notes:
//   * Column math ports verbatim: byte mode = pos - POSITIONFROMLINE, char
//     mode = SCI_GETCOLUMN / SCI_FINDCOLUMN (tab width counts, like Windows).
//   * Cursor-position decoding (initCursorPosData) ports byte-for-byte,
//     including the invalid-UTF-8 paths; buffers are always UTF-8 on macOS,
//     so the Windows ANSI special case only triggers for encoding 0 buffers.
//   * Preferences: same GotoLineCol.ini name, [Preferences] section and keys
//     in the plugins config dir.
//   * Command line: NPPM_GETCURRENTCMDLINE + NPPN_CMDLINEPLUGINMSG are host
//     1.1.5+; on 1.1.4 the length probe returns 0 and the feature is dormant
//     (the Windows build gates on an N++ version the same way).
//   * Win32 docked form → AppKit panel (NPPM_DMM_REGISTERPANEL +
//     SETPANELINFO, no dock-side hint — fleet standard); Preferences →
//     non-modal NSPanel; tooltips group: Show is honored, the Windows
//     per-dialog tooltip duration has no AppKit equivalent (key persisted,
//     no effect).
//   * Caret flash thread → dispatch_after with a generation counter.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <dlfcn.h>
#include <sys/stat.h>
#include <fstream>
#include <map>
#include <string>
#include <vector>

#include "NameBlocks.h"

static const char *PLUGIN_NAME = "Goto Line, Column";
static const int nbFunc = 3;
enum { MI_GOTO_PANEL = 0, MI_PREFS_DIALOG = 1, MI_ABOUT_DIALOG = 2 };

NppData  nppData;
FuncItem funcItem[nbFunc];

// --- strings (localization.h parity) -----------------------------------------

#define GOLINECOL_LABEL_GOLINE    "Goto line:"
#define GOLINECOL_LABEL_BYTE_COL  "Byte column:"
#define GOLINECOL_LABEL_CHAR_COL  "Char column:"
#define GOLINECOL_MAX_FOR_FILE    "[Max for file: "
#define GOLINECOL_MAX_FOR_LINE    "[Max for line: "
#define GOLINECOL_TAB_SINGLE_COL  "Each TAB char will count as single column"
#define GOLINECOL_TAB_MULTI_COL   "Each TAB char will count as "
#define GOLINECOL_TAB_COLUMNS     " columns"
#define GOLINECOL_UTF8_SINGLE_COL "Each multibyte UTF-8 char will count as single column"
#define GOLINECOL_UTF8_MULTI_COL  "Each multibyte UTF-8 char will count as multiple columns"

#define CUR_POS_DATA_LINE          "       Line: "
#define CUR_POS_DATA_CHAR_COL      "Char Column: "
#define CUR_POS_DATA_BYTE_COL      "Byte Column: "
#define CUR_POS_DATA_ANSI_BYTE     "  ANSI Byte: "
#define CUR_POS_DATA_INVALID_UTF8  "Invalid UTF-8 Byte Sequence!"
#define CUR_POS_DATA_UTF8_BYTES    "UTF-8 Bytes: "
#define CUR_POS_DATA_UNICODE       "    Unicode: "
#define CUR_POS_DATA_UNICODE_BLOCK " Char Block: "

#define BUFFER_500 500
#define BUFFER_100 100
#define BUFFER_20  20

// --- host helpers -------------------------------------------------------------

namespace {

intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

NppHandle currentScintilla() {
    int which = -1;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    if (which == 0) return nppData._scintillaMainHandle;
    if (which == 1) return nppData._scintillaSecondHandle;
    return 0;
}

intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(h, msg, w, l);
}

std::string moduleDirUtf8() {
    Dl_info info;
    if (dladdr((const void *)&PLUGIN_NAME, &info) && info.dli_fname) {
        std::string p(info.dli_fname);
        size_t slash = p.find_last_of('/');
        if (slash != std::string::npos) p.resize(slash);
        return p;
    }
    return std::string();
}

void setFocusOnEditor() {
    if (npp(NPPM_FOCUSEDITOR))   // host 1.1.5+; returns 0 earlier
        return;
    NppHandle h = currentScintilla();
    if (h) sci(h, SCI_GRABFOCUS);
}

// --- preferences ---------------------------------------------------------------

struct AllPreferences {
    int fillOnFocus = 1;
    int fillOnTabChange = 1;
    int showCalltip = 1;
    int braceHilite = 1;
    int useByteCol = 1;
    int centerCaret = 1;
    int edgeBuffer = 10;
    int caretFlashSeconds = 3;
    int showTooltip = 1;
    int tooltipSeconds = 20;
    int cmdProcHidden = 1;
    int cmdProcPersist = 0;
};

AllPreferences allPrefs;

class PrefsIO {
public:
    void init() {
        char buf[2048] = {0};
        npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(buf), (intptr_t)buf);
        if (!buf[0]) return;
        mkdir(buf, 0755);
        path_ = std::string(buf) + "/GotoLineCol.ini";
        load();
        struct stat st{};
        if (stat(path_.c_str(), &st) != 0) save();
    }
    void load() {
        values_.clear();
        std::ifstream ss(path_);
        std::string line, section;
        while (std::getline(ss, line)) {
            while (!line.empty() && (line.back() == '\r' || line.back() == '\n'))
                line.pop_back();
            if (line.empty() || line[0] == ';') continue;
            if (line.front() == '[' && line.back() == ']') {
                section = line.substr(1, line.size() - 2);
                continue;
            }
            size_t eq = line.find('=');
            if (eq != std::string::npos && section == "Preferences")
                values_[line.substr(0, eq)] = line.substr(eq + 1);
        }
        allPrefs.fillOnFocus = get("FillOnFocus", 1);
        allPrefs.fillOnTabChange = get("FillOnTabChange", 1);
        allPrefs.showCalltip = get("ShowCallTip", 1);
        allPrefs.braceHilite = get("BraceHighlight", 1);
        allPrefs.useByteCol = get("UseByteCol", 1);
        allPrefs.centerCaret = get("CenterCaret", 1);
        allPrefs.edgeBuffer = clampInt(get("EdgeBuffer", 10), 1, 20);
        allPrefs.caretFlashSeconds = clampInt(get("FlashSeconds", 3), 1, 10);
        allPrefs.showTooltip = get("ShowTooltip", 1);
        allPrefs.tooltipSeconds = clampInt(get("TooltipSeconds", 20), 1, 30);
        allPrefs.cmdProcHidden = get("CmdProcHidden", 1);
        allPrefs.cmdProcPersist = get("CmdProcPersist", 0);
    }
    void save() {
        if (path_.empty()) return;
        set("FillOnFocus", allPrefs.fillOnFocus);
        set("FillOnTabChange", allPrefs.fillOnTabChange);
        set("ShowCallTip", allPrefs.showCalltip);
        set("BraceHighlight", allPrefs.braceHilite);
        set("UseByteCol", allPrefs.useByteCol);
        set("CenterCaret", allPrefs.centerCaret);
        set("EdgeBuffer", allPrefs.edgeBuffer);
        set("FlashSeconds", allPrefs.caretFlashSeconds);
        set("ShowTooltip", allPrefs.showTooltip);
        set("TooltipSeconds", allPrefs.tooltipSeconds);
        set("CmdProcHidden", allPrefs.cmdProcHidden);
        set("CmdProcPersist", allPrefs.cmdProcPersist);
        std::ofstream out(path_, std::ios::trunc);
        out << "[Preferences]\n";
        for (auto &kv : values_) out << kv.first << "=" << kv.second << "\n";
    }

private:
    static int clampInt(int v, int lo, int hi) {
        return v < lo ? lo : (v > hi ? hi : v);
    }
    int get(const char *k, int def) {
        auto it = values_.find(k);
        return it == values_.end() ? def : atoi(it->second.c_str());
    }
    void set(const char *k, int v) { values_[k] = std::to_string(v); }
    std::string path_;
    std::map<std::string, std::string> values_;
};

PrefsIO prefsIO;
NameBlocks nameBlocks;

// --- command line options (CommandLineOptions.cpp port, UTF-8) ------------------

struct FilePathEntry {
    std::string pathUpper;
    bool hasRoot = false;
};

class CommandLineOptions {
public:
    int cmdLineNum = -1;
    int cmdColNum = -1;
    std::vector<FilePathEntry> filePaths;

    void scan() {
        intptr_t need = npp(NPPM_GETCURRENTCMDLINE, 0, 0);
        if (need <= 0) return;   // host < 1.1.5, or empty — feature dormant
        std::string cmdLine((size_t)need + 1, '\0');
        npp(NPPM_GETCURRENTCMDLINE, (uintptr_t)need + 1, (intptr_t)cmdLine.data());
        cmdLine.resize(strlen(cmdLine.c_str()));
        parse(cmdLine);
    }

    bool gotoCol(int &lineNum, int &colNum, bool bPersist) {
        if (cmdLineNum < 0 || cmdColNum < 0) return false;
        if (filePaths.empty()) return false;
        NppHandle h = currentScintilla();
        if (!h) return false;

        char filePath[2048] = {0}, fileName[1024] = {0};
        npp(NPPM_GETFULLCURRENTPATH, sizeof(filePath), (intptr_t)filePath);
        npp(NPPM_GETFILENAME, sizeof(fileName), (intptr_t)fileName);
        std::string pathUpper = upper(filePath), nameUpper = upper(fileName);

        int match = -1;
        for (size_t i = 0; i < filePaths.size(); i++) {
            if (filePaths[i].pathUpper ==
                (filePaths[i].hasRoot ? pathUpper : nameUpper)) {
                match = (int)i;
                break;
            }
        }
        if (match < 0) return false;

        intptr_t curLine =
            sci(h, SCI_LINEFROMPOSITION, (uintptr_t)sci(h, SCI_GETCURRENTPOS));
        if (curLine + 1 == cmdLineNum) {
            if (!bPersist) filePaths.erase(filePaths.begin() + match);
            lineNum = cmdLineNum;
            colNum = cmdColNum;
            return true;
        }
        return false;
    }

private:
    static std::string upper(const std::string &s) {
        NSString *n = [NSString stringWithUTF8String:s.c_str()];
        return n ? std::string(n.uppercaseString.UTF8String) : s;
    }

    static std::string squeeze(std::string s) {
        // strip leading spaces + collapse runs of spaces
        size_t b = s.find_first_not_of(' ');
        s = (b == std::string::npos) ? std::string() : s.substr(b);
        std::string out;
        bool prevSpace = false;
        for (char c : s) {
            if (c == ' ') {
                if (!prevSpace) out += c;
                prevSpace = true;
            } else {
                out += c;
                prevSpace = false;
            }
        }
        return out;
    }

    void parse(std::string cmdLine) {
        cmdLine = squeeze(cmdLine);
        bool bLineNumFound = false, bColNumFound = false;
        filePaths.clear();

        while (!cmdLine.empty()) {
            bool bQuoted = cmdLine[0] == '"';
            size_t nOptEnd = cmdLine.find(bQuoted ? '"' : ' ', 1);
            size_t off = bQuoted ? 1 : 0;
            std::string opt;

            if (nOptEnd == std::string::npos) {
                opt = cmdLine.substr(off);
                cmdLine.clear();
            } else {
                opt = cmdLine.substr(off, nOptEnd - off);
                cmdLine = (nOptEnd + 1 < cmdLine.size())
                              ? cmdLine.substr(nOptEnd + 1)
                              : std::string();
                size_t b = cmdLine.find_first_not_of(' ');
                cmdLine = (b == std::string::npos) ? std::string() : cmdLine.substr(b);
            }
            if (opt.empty()) continue;

            if (opt.compare(0, 2, "-n") == 0) {
                if (!bLineNumFound) {
                    cmdLineNum = atoi(opt.c_str() + 2);
                    bLineNumFound = true;
                }
            } else if (opt.compare(0, 2, "-c") == 0) {
                if (!bColNumFound) {
                    cmdColNum = atoi(opt.c_str() + 2);
                    bColNumFound = true;
                }
            } else if (opt.compare(0, 15, "-pluginMessage=") == 0) {
                scanGLC(opt.substr(15));
            } else if (opt[0] == '-') {
                continue;
            } else {
                FilePathEntry fp;
                fp.hasRoot = opt[0] == '/' || opt[0] == '~';
                std::string p = opt;
                if (!fp.hasRoot) {
                    size_t slash = p.find_last_of('/');
                    if (slash != std::string::npos) p = p.substr(slash + 1);
                }
                fp.pathUpper = upper(p);
                filePaths.push_back(fp);
            }
        }
    }

public:
    void scanPluginMessage(std::string msg) {
        if (!msg.empty() && msg.front() == '"' && msg.size() >= 2)
            msg = msg.substr(1, msg.size() - 2);
        msg = squeeze(msg);
        while (!msg.empty()) {
            size_t nOptEnd = msg.find(' ', 1);
            std::string opt;
            if (nOptEnd == std::string::npos) {
                opt = msg;
                msg.clear();
            } else {
                opt = msg.substr(0, nOptEnd);
                msg = squeeze(msg.substr(nOptEnd + 1));
            }
            if (opt.compare(0, 3, "GLC") == 0) {
                scanGLC(opt.substr(3));
                break;
            }
        }
    }

    void scanGLC(std::string glc) {
        while (!glc.empty()) {
            size_t nOptEnd = glc.find(';', 1);
            std::string opt;
            if (nOptEnd == std::string::npos) {
                opt = glc;
                glc.clear();
            } else {
                opt = glc.substr(0, nOptEnd);
                glc = glc.substr(nOptEnd + 1);
            }
            if (opt.empty()) continue;
            char key = opt[0];
            int val = atoi(opt.c_str() + 1);
            switch (key) {
            case 'b': allPrefs.useByteCol = (val != 0); break;
            case 'c': allPrefs.centerCaret = (val != 0); break;
            case 'd': allPrefs.showCalltip = (val != 0); break;
            case 'e': allPrefs.edgeBuffer = val < 1 ? 1 : (val > 20 ? 20 : val); break;
            case 'f': allPrefs.caretFlashSeconds = val < 1 ? 1 : (val > 10 ? 10 : val); break;
            case 'h': allPrefs.braceHilite = (val != 0); break;
            case 'p': allPrefs.cmdProcPersist = (val != 0); break;
            case 'q': allPrefs.cmdProcHidden = (val != 0); break;
            default: break;
            }
        }
    }
};

CommandLineOptions cmdOpt;
bool g_newCmdLine = false;

} // namespace

// --- panel ----------------------------------------------------------------------

@interface GotoPanelController : NSObject <NSTextFieldDelegate>
@property(readonly) NSView *rootView;
- (void)updatePanelInfo;
- (void)updatePanelColPos;
- (void)loadCursorPosData;
- (void)clearCalltip;
- (void)navigate;
@end

@interface GlcPrefsController : NSObject
- (void)show;
@end

namespace {

GotoPanelController *g_panel = nil;
GlcPrefsController *g_prefs = nil;
intptr_t g_panelHandle = 0;
bool g_panelShown = false;
uint64_t g_flashGeneration = 0;
double g_calltipShownAt = 0;
char g_cursorPosData[BUFFER_500] = {0};

void ensurePanelRegistered();
void showPanel(bool show);
void togglePanel();
void showPrefsDialog();
void showAboutDialog();

// Ports GotoLineColPanel::initCursorPosData verbatim.
void initCursorPosData(NppHandle hSci, intptr_t line, intptr_t column, intptr_t atPos) {
    unsigned char atChar;
    intptr_t colPos;
    std::string unicodeBlock, unicodeName;

    colPos = sci(hSci, SCI_GETCOLUMN, (uintptr_t)atPos) + 1;
    atChar = (unsigned char)sci(hSci, SCI_GETCHARAT, (uintptr_t)atPos);

    snprintf(g_cursorPosData, BUFFER_500, "%s%lld\n%s%lld\n%s%lld\n\n%s0x%X [%u]",
             CUR_POS_DATA_LINE, (long long)line,
             CUR_POS_DATA_CHAR_COL, (long long)colPos,
             CUR_POS_DATA_BYTE_COL, (long long)column,
             CUR_POS_DATA_ANSI_BYTE, atChar, atChar);

    if ((atChar & 0x80) == 0 ||
        npp(NPPM_GETBUFFERENCODING, (uintptr_t)npp(NPPM_GETCURRENTBUFFERID)) == 0) {
        nameBlocks.getUnicodeBlockAndName(atChar, unicodeBlock, unicodeName);
        size_t len = strlen(g_cursorPosData);
        snprintf(g_cursorPosData + len, BUFFER_500 - len, "\n%s%s\n%s",
                 CUR_POS_DATA_UNICODE_BLOCK, unicodeBlock.c_str(), unicodeName.c_str());
        return;
    }

    intptr_t utf8StartPos = atPos;
    unsigned char utf8StartChar = atChar;

    while ((utf8StartChar & 0xC0) == 0x80 && atPos - utf8StartPos < 3) {
        utf8StartPos--;
        utf8StartChar = (unsigned char)sci(hSci, SCI_GETCHARAT, (uintptr_t)utf8StartPos);
    }

    if ((utf8StartChar & 0x40) == 0) {
        size_t len = strlen(g_cursorPosData);
        snprintf(g_cursorPosData + len, BUFFER_500 - len, "\n%s", CUR_POS_DATA_INVALID_UTF8);
        return;
    }

    unsigned char utf8ByteChar;
    intptr_t utf8BytePos = utf8StartPos;
    int unicodeHead = 0, unicodeTail = 0;
    bool atMark;
    char utf8Text[BUFFER_100];

    atMark = (utf8StartPos == atPos);
    snprintf(utf8Text, BUFFER_100, "%s%s0x%X%s", CUR_POS_DATA_UTF8_BYTES,
             (atMark ? "<" : ""), utf8StartChar, (atMark ? ">" : ""));

    if ((utf8StartChar & 0xC0) == 0xC0) {
        atMark = (++utf8BytePos == atPos);
        utf8ByteChar = (unsigned char)sci(hSci, SCI_GETCHARAT, (uintptr_t)utf8BytePos);
        size_t l = strlen(utf8Text);
        snprintf(utf8Text + l, BUFFER_100 - l, " %s0x%X%s",
                 (atMark ? "<" : ""), utf8ByteChar, (atMark ? ">" : ""));
        unicodeHead = (utf8StartChar & 31) << 6;
        unicodeTail = (utf8ByteChar & 63);
    }
    if ((utf8StartChar & 0xE0) == 0xE0) {
        atMark = (++utf8BytePos == atPos);
        utf8ByteChar = (unsigned char)sci(hSci, SCI_GETCHARAT, (uintptr_t)utf8BytePos);
        size_t l = strlen(utf8Text);
        snprintf(utf8Text + l, BUFFER_100 - l, " %s0x%X%s",
                 (atMark ? "<" : ""), utf8ByteChar, (atMark ? ">" : ""));
        unicodeHead = (utf8StartChar & 15) << 12;
        unicodeTail = (unicodeTail << 6) + (utf8ByteChar & 63);
    }
    if ((utf8StartChar & 0xF0) == 0xF0) {
        atMark = (++utf8BytePos == atPos);
        utf8ByteChar = (unsigned char)sci(hSci, SCI_GETCHARAT, (uintptr_t)utf8BytePos);
        atMark = (utf8BytePos == atPos);
        size_t l = strlen(utf8Text);
        snprintf(utf8Text + l, BUFFER_100 - l, " %s0x%X%s",
                 (atMark ? "<" : ""), utf8ByteChar, (atMark ? ">" : ""));
        unicodeHead = (utf8StartChar & 7) << 18;
        unicodeTail = (unicodeTail << 6) + (utf8ByteChar & 63);
    }

    if (atPos > utf8BytePos) {
        size_t l = strlen(g_cursorPosData);
        snprintf(g_cursorPosData + l, BUFFER_500 - l, "\n%s", CUR_POS_DATA_INVALID_UTF8);
    } else {
        char unicodePoint[BUFFER_20];
        snprintf(unicodePoint, BUFFER_20, "%X", (unicodeHead + unicodeTail));
        size_t l = strlen(g_cursorPosData);
        snprintf(g_cursorPosData + l, BUFFER_500 - l, "\n%s\n%sU+%s%s", utf8Text,
                 CUR_POS_DATA_UNICODE,
                 ((strlen(unicodePoint) % 2 == 0) ? "" : "0"), unicodePoint);
    }

    nameBlocks.getUnicodeBlockAndName(unicodeHead + unicodeTail, unicodeBlock, unicodeName);
    size_t l = strlen(g_cursorPosData);
    snprintf(g_cursorPosData + l, BUFFER_500 - l, "\n%s%s\n%s",
             CUR_POS_DATA_UNICODE_BLOCK, unicodeBlock.c_str(), unicodeName.c_str());
}

} // namespace

@implementation GotoPanelController {
    NSView *_root;
    NSTextField *_lineField, *_colField;
    NSStepper *_lineStepper, *_colStepper;
    NSTextField *_lineRange, *_colRange;
    NSTextField *_colLabel, *_tabNote, *_utf8Note;
    NSButton *_byteColCheck;
    NSTextField *_infoField;
}

static NSTextField *glcLabel(NSString *text) {
    NSTextField *l = [NSTextField labelWithString:text];
    l.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    return l;
}

- (NSView *)rootView {
    if (_root) return _root;

    // Frame-based container (host places panels by frame); the stack is
    // pinned inside with constraints.
    _root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 520)];
    _root.translatesAutoresizingMaskIntoConstraints = YES;
    _root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    _lineField = [NSTextField textFieldWithString:@"1"];
    _lineField.delegate = self;
    _lineField.alignment = NSTextAlignmentRight;
    _colField = [NSTextField textFieldWithString:@"1"];
    _colField.alignment = NSTextAlignmentRight;
    [_lineField.widthAnchor constraintEqualToConstant:70].active = YES;
    [_colField.widthAnchor constraintEqualToConstant:70].active = YES;

    _lineStepper = [[NSStepper alloc] init];
    _lineStepper.minValue = 1;
    _lineStepper.maxValue = 1e12;
    _lineStepper.increment = 1;
    _lineStepper.valueWraps = NO;
    _lineStepper.target = self;
    _lineStepper.action = @selector(lineStepped:);

    _colStepper = [[NSStepper alloc] init];
    _colStepper.minValue = 1;
    _colStepper.maxValue = 1e12;
    _colStepper.increment = 1;
    _colStepper.valueWraps = NO;
    _colStepper.target = self;
    _colStepper.action = @selector(colStepped:);

    _lineRange = glcLabel(@"[Max for file: 1]");
    _colRange = glcLabel(@"[Max for line: 1]");

    NSTextField *lineLabel = [NSTextField labelWithString:@GOLINECOL_LABEL_GOLINE];
    _colLabel = [NSTextField labelWithString:@GOLINECOL_LABEL_BYTE_COL];

    NSStackView *row1 = [NSStackView stackViewWithViews:@[ lineLabel, _lineField, _lineStepper, _lineRange ]];
    NSStackView *row2 = [NSStackView stackViewWithViews:@[ _colLabel, _colField, _colStepper, _colRange ]];

    NSButton *goBtn = [NSButton buttonWithTitle:@"Go" target:self action:@selector(goClicked:)];
    goBtn.keyEquivalent = @"\r";
    NSButton *closeBtn = [NSButton buttonWithTitle:@"Close" target:self action:@selector(closeClicked:)];
    NSButton *prefsBtn = [NSButton buttonWithTitle:@"Preferences" target:self action:@selector(prefsClicked:)];
    NSStackView *row3 = [NSStackView stackViewWithViews:@[ goBtn, closeBtn, prefsBtn ]];

    _byteColCheck = [NSButton checkboxWithTitle:@"Use byte count for column value computation"
                                         target:self
                                         action:@selector(byteColToggled:)];
    _byteColCheck.state = allPrefs.useByteCol ? NSControlStateValueOn : NSControlStateValueOff;
    _byteColCheck.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];

    _tabNote = glcLabel(@GOLINECOL_TAB_SINGLE_COL);
    _utf8Note = glcLabel(@GOLINECOL_UTF8_MULTI_COL);

    NSTextField *infoHeader = [NSTextField labelWithString:@"Cursor Position Data"];
    infoHeader.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];

    NSButton *aboutBtn = [[NSButton alloc] init];
    aboutBtn.bezelStyle = NSBezelStyleHelpButton;
    aboutBtn.title = @"";
    aboutBtn.target = self;
    aboutBtn.action = @selector(aboutClicked:);
    NSStackView *row4 = [NSStackView stackViewWithViews:@[ infoHeader, aboutBtn ]];
    row4.spacing = 12;

    _infoField = [NSTextField wrappingLabelWithString:@""];
    _infoField.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    _infoField.selectable = YES;

    NSStackView *stack = [NSStackView stackViewWithViews:@[
        row1, row2, row3, _byteColCheck, _tabNote, _utf8Note, row4, _infoField
    ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    [stack setCustomSpacing:14 afterView:row3];
    [stack setCustomSpacing:14 afterView:_utf8Note];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_root addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:_root.leadingAnchor constant:10],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:_root.trailingAnchor constant:-10],
        [stack.topAnchor constraintEqualToAnchor:_root.topAnchor constant:10],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:_root.bottomAnchor constant:-10],
    ]];
    return _root;
}

- (intptr_t)lineCount {
    NppHandle h = currentScintilla();
    return h ? sci(h, SCI_GETLINECOUNT) : 1;
}

- (intptr_t)inputLineValidated {
    intptr_t line = _lineField.integerValue;
    if (line < 1) line = 1;
    intptr_t count = [self lineCount];
    return line > count ? count : line;
}

- (intptr_t)inputColumn {
    intptr_t col = _colField.integerValue;
    return col < 1 ? 1 : col;
}

// Ports getLineMaxPos.
- (intptr_t)lineMaxPos:(intptr_t)line {
    NppHandle h = currentScintilla();
    if (!h) return 1;
    intptr_t endPos = sci(h, SCI_GETLINEENDPOSITION, (uintptr_t)(line - 1));
    intptr_t col = allPrefs.useByteCol
        ? endPos - sci(h, SCI_POSITIONFROMLINE, (uintptr_t)(line - 1))
        : sci(h, SCI_GETCOLUMN, (uintptr_t)endPos);
    return col + 1;
}

- (void)updateLineRangeText {
    _lineRange.stringValue = [NSString stringWithFormat:@"%s%ld]",
                              GOLINECOL_MAX_FOR_FILE, (long)[self lineCount]];
}

- (void)updateColumnRangeTextForLine:(intptr_t)line {
    _colRange.stringValue = [NSString stringWithFormat:@"%s%ld]",
                             GOLINECOL_MAX_FOR_LINE, (long)[self lineMaxPos:line]];
}

- (void)updatePanelInfo {
    NppHandle h = currentScintilla();
    if (!h) return;
    (void)self.rootView;

    _colLabel.stringValue = allPrefs.useByteCol ? @GOLINECOL_LABEL_BYTE_COL
                                                : @GOLINECOL_LABEL_CHAR_COL;
    intptr_t tabWidth = allPrefs.useByteCol ? 1 : sci(h, SCI_GETTABWIDTH);
    _tabNote.stringValue = (tabWidth == 1)
        ? @GOLINECOL_TAB_SINGLE_COL
        : [NSString stringWithFormat:@"%s%ld%s", GOLINECOL_TAB_MULTI_COL,
           (long)tabWidth, GOLINECOL_TAB_COLUMNS];
    _utf8Note.stringValue = allPrefs.useByteCol ? @GOLINECOL_UTF8_MULTI_COL
                                                : @GOLINECOL_UTF8_SINGLE_COL;
    _byteColCheck.state = allPrefs.useByteCol ? NSControlStateValueOn : NSControlStateValueOff;
    [self updatePanelColPos];
}

- (void)updatePanelColPos {
    NppHandle h = currentScintilla();
    if (!h) return;
    intptr_t pos = sci(h, SCI_GETCURRENTPOS);
    intptr_t line = sci(h, SCI_LINEFROMPOSITION, (uintptr_t)pos) + 1;
    intptr_t col = (allPrefs.useByteCol
        ? pos - sci(h, SCI_POSITIONFROMLINE, (uintptr_t)(line - 1))
        : sci(h, SCI_GETCOLUMN, (uintptr_t)pos)) + 1;

    _lineField.integerValue = line;
    _lineStepper.integerValue = line;
    [self updateLineRangeText];
    _colField.integerValue = col;
    _colStepper.integerValue = col;
    [self updateColumnRangeTextForLine:line];
}

// Ports setDocumentColumn.
- (intptr_t)setDocumentColumn:(NppHandle)h
                         line:(intptr_t)line
                 lineStartPos:(intptr_t)lineStartPos
                   lineMaxPos:(intptr_t)lineMaxPos
                       column:(intptr_t)column {
    column = column < 1 ? 1 : (column > lineMaxPos ? lineMaxPos : column);
    intptr_t gotoPos = allPrefs.useByteCol
        ? lineStartPos + column - 1
        : sci(h, SCI_FINDCOLUMN, (uintptr_t)(line - 1), column - 1);
    sci(h, SCI_GOTOPOS, (uintptr_t)gotoPos);
    return gotoPos;
}

- (void)navigateToLine:(intptr_t)line column:(intptr_t)column {
    NppHandle h = currentScintilla();
    if (!h) return;

    sci(h, SCI_ENSUREVISIBLE, (uintptr_t)(line - 1));
    intptr_t lineMaxPos = [self lineMaxPos:line];
    intptr_t lineStartPos = sci(h, SCI_POSITIONFROMLINE, (uintptr_t)(line - 1));

    if (allPrefs.centerCaret) {
        sci(h, SCI_SETXCARETPOLICY, CARET_JUMPS | CARET_EVEN, 0);
        sci(h, SCI_SETYCARETPOLICY, CARET_JUMPS | CARET_EVEN, 0);
    } else {
        sci(h, SCI_SETXCARETPOLICY, 0, 0);
        sci(h, SCI_SETYCARETPOLICY, 0, 0);
        [self setDocumentColumn:h line:line lineStartPos:lineStartPos
                     lineMaxPos:lineMaxPos column:column - allPrefs.edgeBuffer];
        [self setDocumentColumn:h line:line lineStartPos:lineStartPos
                     lineMaxPos:lineMaxPos column:column + allPrefs.edgeBuffer];
    }

    intptr_t atPos = [self setDocumentColumn:h line:line lineStartPos:lineStartPos
                                  lineMaxPos:lineMaxPos column:column];
    setFocusOnEditor();

    if (allPrefs.showCalltip) {
        initCursorPosData(h, line, (atPos - lineStartPos + 1), atPos);
        sci(h, SCI_CALLTIPSHOW, (uintptr_t)atPos, (intptr_t)g_cursorPosData);
        g_calltipShownAt = [NSDate timeIntervalSinceReferenceDate];
    }

    // Caret flash (Windows: a thread + Sleep; here a generation-counted
    // dispatch_after so overlapping jumps don't fight).
    uint64_t gen = ++g_flashGeneration;
    intptr_t prevCaret = sci(h, SCI_GETCARETSTYLE);
    sci(h, SCI_SETCARETSTYLE, CARETSTYLE_BLOCK);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(allPrefs.caretFlashSeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gen != g_flashGeneration) return;
        NppHandle hh = currentScintilla();
        if (!hh) return;
        sci(hh, SCI_SETCARETSTYLE, (uintptr_t)prevCaret);
        if (allPrefs.braceHilite)
            sci(hh, SCI_BRACEHIGHLIGHT, (uintptr_t)sci(hh, SCI_GETCURRENTPOS), -1);
    });
}

- (void)navigate {
    [self navigateToLine:[self inputLineValidated] column:[self inputColumn]];
}

- (void)loadCursorPosData {
    NppHandle h = currentScintilla();
    if (!h || !_infoField) return;
    intptr_t curPos = sci(h, SCI_GETCURRENTPOS);
    intptr_t curLine = sci(h, SCI_LINEFROMPOSITION, (uintptr_t)curPos);
    intptr_t lineStart = sci(h, SCI_POSITIONFROMLINE, (uintptr_t)curLine);
    initCursorPosData(h, curLine + 1, (curPos - lineStart + 1), curPos);
    _infoField.stringValue = [NSString stringWithUTF8String:g_cursorPosData] ?: @"";
}

- (void)clearCalltip {
    // Don't cancel the calltip we JUST showed from our own navigation
    // (the resulting SCN_UPDATEUI arrives after the show on this host).
    if ([NSDate timeIntervalSinceReferenceDate] - g_calltipShownAt < 0.3) return;
    NppHandle h = currentScintilla();
    if (h) sci(h, SCI_CALLTIPCANCEL);
}

// --- actions ---

- (void)controlTextDidChange:(NSNotification *)note {
    if (note.object == _lineField)
        [self updateColumnRangeTextForLine:[self inputLineValidated]];
}

- (void)lineStepped:(NSStepper *)stepper {
    intptr_t line = stepper.integerValue;
    intptr_t count = [self lineCount];
    if (line > count) { line = count; stepper.integerValue = line; }
    _lineField.integerValue = line;
    [self updateColumnRangeTextForLine:line];
    [self navigate];
}

- (void)colStepped:(NSStepper *)stepper {
    _colField.integerValue = stepper.integerValue;
    [self navigate];
}

- (void)goClicked:(id)sender { [self navigate]; }

- (void)closeClicked:(id)sender {
    setFocusOnEditor();
    showPanel(false);
}

- (void)prefsClicked:(id)sender { showPrefsDialog(); }
- (void)aboutClicked:(id)sender { showAboutDialog(); }

- (void)byteColToggled:(NSButton *)check {
    allPrefs.useByteCol = (check.state == NSControlStateValueOn);
    prefsIO.save();
    [self updatePanelInfo];
}

@end

// --- preferences dialog -----------------------------------------------------------

@implementation GlcPrefsController {
    NSPanel *_panel;
    NSButton *_fillFocus, *_fillTab, *_calltip, *_hilite, *_center, *_tipShow;
    NSSlider *_edge, *_flash;
    NSTextField *_edgeVal, *_flashVal, *_tipDur;
}

- (void)buildIfNeeded {
    if (_panel) return;

    _fillFocus = [NSButton checkboxWithTitle:@"Auto-fill on Panel Focus" target:nil action:nil];
    _fillTab = [NSButton checkboxWithTitle:@"Auto-fill on Document Tab Change" target:nil action:nil];
    _calltip = [NSButton checkboxWithTitle:@"Display character code at destination" target:nil action:nil];
    _hilite = [NSButton checkboxWithTitle:@"Highlight character at destination" target:nil action:nil];
    _center = [NSButton checkboxWithTitle:@"Cursor is centered in the editor at destination" target:nil action:nil];

    _edge = [NSSlider sliderWithValue:10 minValue:1 maxValue:20 target:self action:@selector(edgeChanged:)];
    _edgeVal = [NSTextField labelWithString:@"10"];
    _flash = [NSSlider sliderWithValue:3 minValue:1 maxValue:10 target:self action:@selector(flashChanged:)];
    _flashVal = [NSTextField labelWithString:@"3"];

    _tipShow = [NSButton checkboxWithTitle:@"Show tooltips" target:nil action:nil];
    _tipDur = [NSTextField textFieldWithString:@"20"];
    [_tipDur.widthAnchor constraintEqualToConstant:50].active = YES;

    NSTextField *edgeLabel = [NSTextField labelWithString:@"Edge Buffer at destination:"];
    NSTextField *flashLabel = [NSTextField labelWithString:@"Cursor Flash duration (in seconds):"];
    NSTextField *tipDurLabel = [NSTextField labelWithString:@"Tooltip duration (in seconds, no effect on macOS):"];
    tipDurLabel.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];

    [_edge.widthAnchor constraintEqualToConstant:220].active = YES;
    [_flash.widthAnchor constraintEqualToConstant:220].active = YES;

    NSStackView *edgeRow = [NSStackView stackViewWithViews:@[ _edge, _edgeVal ]];
    NSStackView *flashRow = [NSStackView stackViewWithViews:@[ _flash, _flashVal ]];
    NSStackView *tipRow = [NSStackView stackViewWithViews:@[ _tipShow, tipDurLabel, _tipDur ]];

    NSButton *okBtn = [NSButton buttonWithTitle:@"OK" target:self action:@selector(okClicked:)];
    okBtn.keyEquivalent = @"\r";
    NSButton *cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    NSButton *defaultsBtn = [NSButton buttonWithTitle:@"Defaults" target:self action:@selector(defaultsClicked:)];
    NSStackView *btnRow = [NSStackView stackViewWithViews:@[ defaultsBtn, cancelBtn, okBtn ]];

    NSStackView *stack = [NSStackView stackViewWithViews:@[
        _fillFocus, _fillTab, _calltip, _hilite, _center,
        edgeLabel, edgeRow, flashLabel, flashRow, tipRow, btnRow
    ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 10;
    stack.edgeInsets = NSEdgeInsetsMake(16, 16, 16, 16);

    _panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 420, 380)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    _panel.title = @"Preferences";
    _panel.releasedWhenClosed = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_panel.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:_panel.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_panel.contentView.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:_panel.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_panel.contentView.bottomAnchor],
    ]];
    [_panel setContentSize:stack.fittingSize];
}

- (void)loadFromPrefs:(const AllPreferences &)p {
    _fillFocus.state = p.fillOnFocus ? NSControlStateValueOn : NSControlStateValueOff;
    _fillTab.state = p.fillOnTabChange ? NSControlStateValueOn : NSControlStateValueOff;
    _calltip.state = p.showCalltip ? NSControlStateValueOn : NSControlStateValueOff;
    _hilite.state = p.braceHilite ? NSControlStateValueOn : NSControlStateValueOff;
    _center.state = p.centerCaret ? NSControlStateValueOn : NSControlStateValueOff;
    _edge.integerValue = p.edgeBuffer;
    _edgeVal.stringValue = [NSString stringWithFormat:@"%d", p.edgeBuffer];
    _flash.integerValue = p.caretFlashSeconds;
    _flashVal.stringValue = [NSString stringWithFormat:@"%d", p.caretFlashSeconds];
    _tipShow.state = p.showTooltip ? NSControlStateValueOn : NSControlStateValueOff;
    _tipDur.integerValue = p.tooltipSeconds;
}

- (void)show {
    [self buildIfNeeded];
    [self loadFromPrefs:allPrefs];
    [_panel center];
    [_panel makeKeyAndOrderFront:nil];
}

- (void)edgeChanged:(NSSlider *)s { _edgeVal.stringValue = [NSString stringWithFormat:@"%ld", (long)s.integerValue]; }
- (void)flashChanged:(NSSlider *)s { _flashVal.stringValue = [NSString stringWithFormat:@"%ld", (long)s.integerValue]; }

- (void)okClicked:(id)sender {
    allPrefs.fillOnFocus = _fillFocus.state == NSControlStateValueOn;
    allPrefs.fillOnTabChange = _fillTab.state == NSControlStateValueOn;
    allPrefs.showCalltip = _calltip.state == NSControlStateValueOn;
    allPrefs.braceHilite = _hilite.state == NSControlStateValueOn;
    allPrefs.centerCaret = _center.state == NSControlStateValueOn;
    allPrefs.edgeBuffer = (int)_edge.integerValue;
    allPrefs.caretFlashSeconds = (int)_flash.integerValue;
    allPrefs.showTooltip = _tipShow.state == NSControlStateValueOn;
    int dur = (int)_tipDur.integerValue;
    allPrefs.tooltipSeconds = dur < 1 ? 1 : (dur > 30 ? 30 : dur);
    prefsIO.save();
    [g_panel updatePanelInfo];
    [_panel orderOut:nil];
}

- (void)cancelClicked:(id)sender { [_panel orderOut:nil]; }

- (void)defaultsClicked:(id)sender {
    AllPreferences defaults;
    [self loadFromPrefs:defaults];
}

@end

// --- panel plumbing + commands ------------------------------------------------------

namespace {

void ensurePanelRegistered() {
    if (g_panelHandle) return;
    if (!g_panel) g_panel = [[GotoPanelController alloc] init];
    g_panelHandle = npp(NPPM_DMM_REGISTERPANEL, (uintptr_t)g_panel.rootView,
                        (intptr_t)PLUGIN_NAME);
    if (g_panelHandle) {
        NppPanelInfo info{};
        info.moduleName = "GotoLineCol";
        info.cmdIndex = MI_GOTO_PANEL;
        npp(NPPM_DMM_SETPANELINFO, (uintptr_t)g_panelHandle, (intptr_t)&info);
    }
}

void showPanel(bool show) {
    ensurePanelRegistered();
    if (!g_panelHandle) return;
    npp(show ? NPPM_DMM_SHOWPANEL : NPPM_DMM_HIDEPANEL, (uintptr_t)g_panelHandle);
    g_panelShown = show;
    npp(NPPM_SETMENUITEMCHECK, (uintptr_t)funcItem[MI_GOTO_PANEL]._cmdID, show);
    if (show) [g_panel updatePanelInfo];
}

void togglePanel() { showPanel(!g_panelShown); }

void showPrefsDialog() {
    if (!g_prefs) g_prefs = [[GlcPrefsController alloc] init];
    [g_prefs show];
}

void showAboutDialog() {
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"Goto Line, Column Plugin for Nextpad++";
    a.informativeText =
        @"Navigate to a line and COLUMN, counting the column in bytes or in "
        @"characters — made for fixed-width data files. Shows the byte value, "
        @"UTF-8 byte sequence, Unicode code point, block and character name at "
        @"the cursor.\n\n"
        @"Command line: -n<line> -c<col> and -pluginMessage=\"GLC...\" options "
        @"(Nextpad++ 1.1.5+).\n\n"
        @"Original Windows plugin by shriprem (GPL-3)\n"
        @"https://github.com/shriprem/GotoLineCol\n\n"
        @"macOS port v1.0.0";
    [a addButtonWithTitle:@"OK"];
    [a runModal];
}

void onBufferActivated() {
    int lineNum = 0, colNum = 0;
    if ((g_panelShown || allPrefs.cmdProcHidden) &&
        cmdOpt.gotoCol(lineNum, colNum, allPrefs.cmdProcPersist)) {
        [g_panel navigateToLine:lineNum column:colNum];
        if (g_panelShown) [g_panel updatePanelColPos];
    } else if (g_panelShown && allPrefs.fillOnTabChange) {
        [g_panel updatePanelInfo];
    }
}

} // namespace

// --- exports --------------------------------------------------------------------------

extern "C" {

NPP_EXPORT void setInfo(struct NppData data) {
    nppData = data;
    prefsIO.init();
    cmdOpt.scan();
    nameBlocks.init(moduleDirUtf8());
}

NPP_EXPORT const char *getName(void) {
    return PLUGIN_NAME;
}

NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    static ShortcutKey keyOpen{};
    keyOpen._isCmd = true;
    keyOpen._key = 0x76; // VK_F7

    snprintf(funcItem[MI_GOTO_PANEL]._itemName,
             sizeof(funcItem[MI_GOTO_PANEL]._itemName), "%s", "Show GotoLineCol Panel");
    funcItem[MI_GOTO_PANEL]._pFunc = togglePanel;
    funcItem[MI_GOTO_PANEL]._pShKey = &keyOpen;

    snprintf(funcItem[MI_PREFS_DIALOG]._itemName,
             sizeof(funcItem[MI_PREFS_DIALOG]._itemName), "%s", "Preferences");
    funcItem[MI_PREFS_DIALOG]._pFunc = showPrefsDialog;

    snprintf(funcItem[MI_ABOUT_DIALOG]._itemName,
             sizeof(funcItem[MI_ABOUT_DIALOG]._itemName), "%s", "About");
    funcItem[MI_ABOUT_DIALOG]._pFunc = showAboutDialog;

    *nbF = nbFunc;
    return funcItem;
}

NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
    case NPPN_BUFFERACTIVATED:
        if (g_newCmdLine) {
            cmdOpt.scan();
            g_newCmdLine = false;
        }
        onBufferActivated();
        break;
    case NPPN_TBMODIFICATION:
        npp(NPPM_ADDTOOLBARICON_FORDARKMODE,
            (uintptr_t)funcItem[MI_GOTO_PANEL]._cmdID, (intptr_t)"goto.png");
        break;
    case NPPN_CMDLINEPLUGINMSG:
        g_newCmdLine = true;
        break;
    case SCN_UPDATEUI:
        if (g_panelShown) {
            [g_panel clearCalltip];
            [g_panel loadCursorPosData];
        }
        break;
    case NPPN_SHUTDOWN:
        if (g_panelHandle) {
            npp(NPPM_DMM_UNREGISTERPANEL, (uintptr_t)g_panelHandle);
            g_panelHandle = 0;
        }
        break;
    default:
        break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}

} // extern "C"
