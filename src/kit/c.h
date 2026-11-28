#include <SDL3/SDL.h>
#include "vendor/stb_truetype.h"
#include "macos/title_bar.h"
#include "macos/live_resize.h"
#include "macos/menu.h"
#include "macos/profiling.h"
// The C library's file system functions: listing directories, file details, the time.
#include <dirent.h>
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>
#include <stdlib.h>
#include <limits.h>
// Regular expressions (regcomp/regexec), for searching.
#include <regex.h>
// tree-sitter: parsing files into syntax trees, for highlighting (see src/editor/syntax_tree.zig).
#include <tree_sitter/api.h>
// Loading installed grammars, which are shared libraries.
#include <dlfcn.h>
