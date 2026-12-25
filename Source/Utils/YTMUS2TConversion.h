#import <Foundation/Foundation.h>

// Device-side Simplified -> Traditional conversion for display text
// (translation lines and Han-script lyric lines). Char-level table
// generated from OpenCC s2t; phrase-level disambiguation stays with
// the server's OpenCC pass. Idempotent on already-traditional text.
NSString *YTMUConvertSimplifiedToTraditional(NSString *text);
