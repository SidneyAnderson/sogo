/*

Find command (Exchange ActiveSync 16.1, [MS-ASCMD] 2.2.1.2) for SOGo.

This file is free software; you can redistribute it and/or modify it under the
terms of the GNU Lesser General Public License as published by the Free
Software Foundation; either version 2, or (at your option) any later version.

*/

#ifndef __SOGOACTIVESYNCDISPATCHERFIND_H__
#define __SOGOACTIVESYNCDISPATCHERFIND_H__

#import "SOGoActiveSyncDispatcher.h"

@class NSData;
@class WOResponse;

@interface SOGoActiveSyncDispatcher (Find)

// Takes the raw WBXML body: the Find code page (25) is unknown to libwbxml
// 0.11.8, so this command doesn't go through -wbxml2xml and -xml2wbxml.
- (void) processFindWithData: (NSData *) theData
                  inResponse: (WOResponse *) theResponse;

@end

#endif /* __SOGOACTIVESYNCDISPATCHERFIND_H__ */
