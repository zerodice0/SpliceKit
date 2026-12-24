#pragma once

#import <Foundation/Foundation.h>

// Main thread only. Keeps native merge decisions without the progress sheet.
BOOL SpliceKit_importFCPXMLTask(id task, id options);
