/*

Find command (Exchange ActiveSync 16.1, [MS-ASCMD] 2.2.1.2) for SOGo.

This file is free software; you can redistribute it and/or modify it under the
terms of the GNU Lesser General Public License as published by the Free
Software Foundation; either version 2, or (at your option) any later version.

Apple Mail searches the mails that are not on the phone with this command, even
when the server only advertises ActiveSync 14.1 and the older Search command:

  <Find xmlns="Find:">
    <SearchId>9B8AF1D0-...</SearchId>
    <ExecuteSearch>
      <MailBoxSearchCriterion>
        <Query>
          <Class xmlns="AirSync:">Email</Class>
          <CollectionId xmlns="AirSync:">mail%2F...</CollectionId>    (optional)
          <FreeText>from:"abc" OR subject:"abc" OR "abc"</FreeText>
        </Query>
        <Options><Range>0-100</Range><DeepTraversal/></Options>
      </MailBoxSearchCriterion>
    </ExecuteSearch>
  </Find>

The parts of this file: a WBXML reader and writer for this one command, a reader
for the query language (a subset of KQL) that produces an IMAP search, and the
command itself.

*/

#import "SOGoActiveSyncDispatcher+Find.h"

#include <stdio.h>
#include <stdlib.h>

#import <Foundation/NSArray.h>
#import <Foundation/NSAutoreleasePool.h>
#import <Foundation/NSCalendarDate.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSException.h>
#import <Foundation/NSString.h>
#import <Foundation/NSTimeZone.h>
#import <Foundation/NSURL.h>
#import <Foundation/NSValue.h>

#import <EOControl/EOQualifier.h>

#import <NGObjWeb/WOContext+SoObjects.h>
#import <NGObjWeb/WOResponse.h>

#import <NGExtensions/NSObject+Logs.h>
#import <NGExtensions/NSString+misc.h>

#import <NGImap4/NGImap4Envelope.h>

#import <SOGo/SOGoCacheGCSObject.h>
#import <SOGo/SOGoSystemDefaults.h>
#import <SOGo/SOGoUser.h>
#import <SOGo/SOGoUserFolder.h>

#import <Mailer/SOGoMailAccount.h>
#import <Mailer/SOGoMailAccounts.h>
#import <Mailer/SOGoMailFolder.h>
#import <Mailer/SOGoMailObject.h>

#import "NSDate+ActiveSync.h"
#import "NSString+ActiveSync.h"
#import "SOGoMailObject+ActiveSync.h"

// Implemented in SOGoMailObject+ActiveSync.m
@interface SOGoMailObject (ActiveSyncFindPrivate)
- (NSString *) _emailAddressesFrom: (NSArray *) enveloppeAddresses;
- (NSString *) _personalNameFrom: (NSArray *) enveloppeAddresses;
- (NSData *) _preferredBodyDataUsingType: (int) theType
                             mimeSupport: (int) theMimeSupport
                              nativeType: (int *) theNativeType;
@end

// Status values of the Find command
#define FIND_STATUS_SUCCESS 1
#define FIND_STATUS_INVALID_REQUEST 2
#define FIND_STATUS_SERVER_ERROR 3

#define FIND_DEFAULT_PAGE 100      // results when the client doesn't send a range
#define FIND_MAX_PAGE 250          // most results in one answer
#define FIND_MAX_OFFSET 10000      // deepest start of a range
#define FIND_MAX_QUERY 2048        // characters of a query
#define FIND_MAX_DEPTH 16          // nested parentheses
#define FIND_MAX_TERMS 64          // words of a query
#define FIND_PREVIEW_LENGTH 255    // characters, [MS-ASCMD] Preview
#define FIND_PREVIEW_SECONDS 2.0   // after this time the rest goes without previews

//
// WBXML, only what the Find command needs
//
enum {
  PAGE_AIRSYNC = 0,
  PAGE_EMAIL = 2,
  PAGE_ITEMOPERATIONS = 20,
  PAGE_EMAIL2 = 22,
  PAGE_FIND = 25
};

#define TAG(page, token) (((page) << 8) | (token))

enum {
  AirSyncServerId = TAG (PAGE_AIRSYNC, 0x0D),
  AirSyncClass = TAG (PAGE_AIRSYNC, 0x10),
  AirSyncCollectionId = TAG (PAGE_AIRSYNC, 0x12),

  EmailDateReceived = TAG (PAGE_EMAIL, 0x0F),
  EmailDisplayTo = TAG (PAGE_EMAIL, 0x11),
  EmailImportance = TAG (PAGE_EMAIL, 0x12),
  EmailSubject = TAG (PAGE_EMAIL, 0x14),
  EmailRead = TAG (PAGE_EMAIL, 0x15),
  EmailFrom = TAG (PAGE_EMAIL, 0x18),

  ItemOperationsStore = TAG (PAGE_ITEMOPERATIONS, 0x07),

  Email2IsDraft = TAG (PAGE_EMAIL2, 0x15),

  FindFind = TAG (PAGE_FIND, 0x05),
  FindMailBoxSearchCriterion = TAG (PAGE_FIND, 0x08),
  FindStatus = TAG (PAGE_FIND, 0x0A),
  FindFreeText = TAG (PAGE_FIND, 0x0B),
  FindRange = TAG (PAGE_FIND, 0x0D),
  FindDeepTraversal = TAG (PAGE_FIND, 0x0E),
  FindResponse = TAG (PAGE_FIND, 0x11),
  FindResult = TAG (PAGE_FIND, 0x12),
  FindProperties = TAG (PAGE_FIND, 0x13),
  FindPreview = TAG (PAGE_FIND, 0x14),
  FindHasAttachments = TAG (PAGE_FIND, 0x15),
  FindTotal = TAG (PAGE_FIND, 0x16),
  FindDisplayCc = TAG (PAGE_FIND, 0x17)
};

static BOOL
_readInteger (const unsigned char *bytes, NSUInteger length, NSUInteger *pos, NSUInteger *value)
{
  unsigned long long v;
  int i;

  v = 0;
  for (i = 0; i < 5 && *pos < length; i++)
    {
      v = (v << 7) | (bytes[*pos] & 0x7F);
      if (!(bytes[(*pos)++] & 0x80))
        {
          *value = (NSUInteger) v;
          return v <= 0xFFFFFFFFULL;
        }
    }

  return NO;
}

//
// Returns the elements of the document as a dictionary: tag => array with the
// text of each occurrence. nil if the document isn't a valid Find request.
//
static NSDictionary *
_elementsFromWBXML (NSData *theData)
{
  NSMutableDictionary *elements;
  NSMutableArray *openTags, *openTexts;
  NSMutableData *text;
  NSString *s;
  NSNumber *tag;
  const unsigned char *bytes;
  NSUInteger length, pos, value, end;
  unsigned char token, page;
  BOOL closes;

  bytes = [theData bytes];
  length = [theData length];
  elements = [NSMutableDictionary dictionary];
  openTags = [NSMutableArray array];
  openTexts = [NSMutableArray array];
  page = 0;

  // Header: version, public id, charset, string table (always empty in ActiveSync)
  if (length < 5)
    return nil;
  pos = 1;
  if (!_readInteger (bytes, length, &pos, &value) ||
      !_readInteger (bytes, length, &pos, &value) ||
      !_readInteger (bytes, length, &pos, &value) ||
      value > length - pos)
    return nil;
  pos += value;

  while (pos < length)
    {
      token = bytes[pos++];
      closes = NO;

      if (token == 0x00) // SWITCH_PAGE
        {
          if (pos >= length)
            return nil;
          page = bytes[pos++];
        }
      else if (token == 0x01) // END
        {
          if (![openTags count])
            return nil;
          closes = YES;
        }
      else if (token == 0x03) // STR_I
        {
          for (end = pos; end < length && bytes[end]; end++);
          if (end >= length || ![openTags count])
            return nil;
          [[openTexts lastObject] appendBytes: bytes + pos  length: end - pos];
          pos = end + 1;
        }
      else if (token == 0xC3) // OPAQUE
        {
          if (!_readInteger (bytes, length, &pos, &value) || value > length - pos || ![openTags count])
            return nil;
          [[openTexts lastObject] appendBytes: bytes + pos  length: value];
          pos += value;
        }
      else if ((token & 0x80) || (token & 0x3F) < 0x05)
        return nil; // attributes, entities, string table: not used by ActiveSync
      else
        {
          if ([openTags count] >= 32)
            return nil;
          [openTags addObject: [NSNumber numberWithInt: TAG (page, token & 0x3F)]];
          [openTexts addObject: [NSMutableData data]];
          closes = !(token & 0x40);
        }

      if (closes)
        {
          tag = [openTags lastObject];
          text = [openTexts lastObject];
          s = [[NSString alloc] initWithData: text  encoding: NSUTF8StringEncoding];
          if (!s)
            return nil;
          if (![elements objectForKey: tag])
            [elements setObject: [NSMutableArray array]  forKey: tag];
          [[elements objectForKey: tag] addObject: s];
          [s release];
          [openTags removeLastObject];
          [openTexts removeLastObject];
        }
    }

  if ([openTags count] || ![elements objectForKey: [NSNumber numberWithInt: FindFind]])
    return nil;

  return elements;
}

static NSString *
_firstText (NSDictionary *theElements, int theTag)
{
  NSArray *values;

  values = [theElements objectForKey: [NSNumber numberWithInt: theTag]];

  return [values count] ? [values objectAtIndex: 0] : nil;
}

//
// Writer. The code page is kept over fragments that are appended later, so
// the whole answer must be written in order.
//
@interface SOGoEASFindWriter : NSObject
{
  NSMutableData *data;
  unsigned char page;
}
- (void) open: (int) theTag;
- (void) close;
- (void) write: (int) theTag  text: (NSString *) theText;
- (void) write: (int) theTag  integer: (int) theValue;
- (NSData *) data;
@end

@implementation SOGoEASFindWriter

- (id) init
{
  if ((self = [super init]))
    {
      data = [[NSMutableData alloc] init];
      page = 0;
      // WBXML 1.3, unknown public id, UTF-8, no string table
      [data appendBytes: "\x03\x01\x6A\x00"  length: 4];
    }

  return self;
}

- (void) dealloc
{
  [data release];
  [super dealloc];
}

- (void) _appendByte: (unsigned char) theByte
{
  [data appendBytes: &theByte  length: 1];
}

- (void) open: (int) theTag
{
  unsigned char tagPage;

  tagPage = theTag >> 8;
  if (tagPage != page)
    {
      [self _appendByte: 0x00];
      [self _appendByte: tagPage];
      page = tagPage;
    }
  [self _appendByte: (theTag & 0x3F) | 0x40];
}

- (void) close
{
  [self _appendByte: 0x01];
}

- (void) write: (int) theTag
          text: (NSString *) theText
{
  NSMutableData *utf8;
  unsigned char *bytes;
  NSUInteger i, length;

  if (![theText length])
    return;

  // Control characters would end the string or break the client's XML
  utf8 = [[[theText dataUsingEncoding: NSUTF8StringEncoding] mutableCopy] autorelease];
  bytes = [utf8 mutableBytes];
  length = [utf8 length];
  if (!length)
    return;
  for (i = 0; i < length; i++)
    if (bytes[i] < 0x20 || bytes[i] == 0x7F)
      bytes[i] = ' ';

  [self open: theTag];
  [self _appendByte: 0x03];
  [data appendData: utf8];
  [self _appendByte: 0x00];
  [self close];
}

- (void) write: (int) theTag
       integer: (int) theValue
{
  [self write: theTag  text: [NSString stringWithFormat: @"%d", theValue]];
}

- (NSData *) data
{
  return data;
}

@end

//
// An IMAP search expression as a qualifier. SOPE doesn't escape the values of
// its own qualifiers and has no NOT for combined ones.
//
@interface SOGoEASFindQualifier : EOQualifier
{
  NSString *expression;
}
- (id) initWithExpression: (NSString *) theExpression;
- (NSException *) appendToImap4SearchString: (NSMutableString *) theSearch;
- (id) imap4SearchString;
@end

@implementation SOGoEASFindQualifier

- (id) initWithExpression: (NSString *) theExpression
{
  if ((self = [super init]))
    expression = [theExpression copy];

  return self;
}

- (void) dealloc
{
  [expression release];
  [super dealloc];
}

- (NSException *) appendToImap4SearchString: (NSMutableString *) theSearch
{
  [theSearch appendString: expression];
  return nil;
}

- (id) imap4SearchString
{
  return expression;
}

- (NSString *) description
{
  return expression;
}

@end

//
// Reads the query. Understood are: words, "several words", field:value with
// = < > <= >= as well, AND, OR, NOT, a leading minus and parentheses. As in KQL,
// terms without an operator between them must all match.
//
// Several words in quotes don't need to stand next to each other: the phone puts
// quotes around everything the user has typed.
//
@interface SOGoEASFindQuery : NSObject
{
  NSString *query;
  NSUInteger pos;
  int depth, terms;
  BOOL searchInBody;
}
+ (NSString *) imapSearchFromQuery: (NSString *) theQuery
                      searchInBody: (BOOL) theSearchInBody;
@end

@interface SOGoEASFindQuery (Private)
- (NSString *) _readOr;
- (void) _removeCoveredByText: (NSMutableArray *) theExpressions;
@end

@implementation SOGoEASFindQuery

- (id) initWithQuery: (NSString *) theQuery
        searchInBody: (BOOL) theSearchInBody
{
  if ((self = [super init]))
    {
      query = [theQuery copy];
      searchInBody = theSearchInBody;
    }

  return self;
}

- (void) dealloc
{
  [query release];
  [super dealloc];
}

static NSString *
_quoted (NSString *theValue)
{
  NSMutableString *s;

  s = [NSMutableString stringWithString: theValue];
  [s replaceOccurrencesOfString: @"\\"  withString: @"\\\\"  options: 0  range: NSMakeRange (0, [s length])];
  [s replaceOccurrencesOfString: @"\""  withString: @"\\\""  options: 0  range: NSMakeRange (0, [s length])];

  return [NSString stringWithFormat: @"\"%@\"", s];
}

// OR and AND of expressions. Double ones are left out; nil if there are none.
static NSString *
_combined (NSArray *theExpressions, BOOL isOr)
{
  NSMutableArray *unique;
  NSString *s;
  int i;

  unique = [NSMutableArray array];
  for (i = 0; i < [theExpressions count]; i++)
    if (![unique containsObject: [theExpressions objectAtIndex: i]])
      [unique addObject: [theExpressions objectAtIndex: i]];

  if (![unique count])
    return nil;
  if ([unique count] == 1)
    return [unique objectAtIndex: 0];
  if (!isOr)
    return [NSString stringWithFormat: @"(%@)", [unique componentsJoinedByString: @" "]];

  s = [unique lastObject];
  for (i = [unique count] - 2; i >= 0; i--)
    s = [NSString stringWithFormat: @"(OR %@ %@)", [unique objectAtIndex: i], s];

  return s;
}

// The words of a value. Single letters and signs only count if there is nothing
// else: Dovecot's full text search doesn't index them and then finds every mail.
- (NSArray *) _wordsFromValue: (NSString *) theValue
{
  NSCharacterSet *spaces, *alphanumerics;
  NSMutableArray *words, *others;
  NSArray *parts;
  NSString *word;
  int i, j, count;

  spaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
  alphanumerics = [NSCharacterSet alphanumericCharacterSet];
  words = [NSMutableArray array];
  others = [NSMutableArray array];
  parts = [theValue componentsSeparatedByCharactersInSet: spaces];

  for (i = 0; i < [parts count]; i++)
    {
      // KQL's * at the end of a word: words are found by their beginning anyway
      word = [[parts objectAtIndex: i] stringByTrimmingCharactersInSet: [NSCharacterSet characterSetWithCharactersInString: @"*"]];
      if (![word length])
        continue;
      if (++terms > FIND_MAX_TERMS)
        break;
      for (j = 0, count = 0; j < [word length] && count < 2; j++)
        if ([alphanumerics characterIsMember: [word characterAtIndex: j]])
          count++;
      [(count > 1 ? words : others) addObject: word];
    }

  return [words count] ? words : others;
}

- (NSString *) _expressionForKeys: (NSArray *) theKeys
                            value: (NSString *) theValue
{
  NSMutableArray *all, *any;
  NSArray *words;
  NSString *word;
  int i, j;

  all = [NSMutableArray array];
  words = [self _wordsFromValue: theValue];

  for (i = 0; i < [words count]; i++)
    {
      word = _quoted ([words objectAtIndex: i]);
      any = [NSMutableArray array];
      for (j = 0; j < [theKeys count]; j++)
        [any addObject: [NSString stringWithFormat: @"%@ %@", [theKeys objectAtIndex: j], word]];
      [all addObject: _combined (any, YES)];
    }

  return _combined (all, NO);
}

- (NSArray *) _textKeys
{
  if (searchInBody)
    return [NSArray arrayWithObject: @"TEXT"];

  return [NSArray arrayWithObjects: @"SUBJECT", @"FROM", @"TO", @"CC", nil];
}

// yyyy-mm-dd, with or without a time behind it
static NSCalendarDate *
_dateFromString (NSString *theValue)
{
  int year, month, day;

  if ([theValue length] < 8 || sscanf ([theValue UTF8String], "%4d-%2d-%2d", &year, &month, &day) != 3 ||
      year < 1970 || year > 9999 || month < 1 || month > 12 || day < 1 || day > 31)
    return nil;

  return [NSCalendarDate dateWithYear: year  month: month  day: day  hour: 12  minute: 0  second: 0
                             timeZone: [NSTimeZone timeZoneWithName: @"GMT"]];
}

static NSString *
_imapDate (NSCalendarDate *theDate, int theDays)
{
  static const char *months[] = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
  NSCalendarDate *date;

  date = [theDate dateByAddingYears: 0  months: 0  days: theDays  hours: 0  minutes: 0  seconds: 0];

  return [NSString stringWithFormat: @"%d-%s-%04d", (int) [date dayOfMonth], months[[date monthOfYear] - 1], (int) [date yearOfCommonEra]];
}

- (NSString *) _expressionForDate: (NSString *) theValue
                         operator: (NSString *) theOperator
{
  NSCalendarDate *from, *to;
  NSRange range;

  range = [theValue rangeOfString: @".."];
  if (range.location != NSNotFound)
    {
      from = _dateFromString ([theValue substringToIndex: range.location]);
      to = _dateFromString ([theValue substringFromIndex: NSMaxRange (range)]);
      if (!from || !to)
        return nil;
      return [NSString stringWithFormat: @"(SENTSINCE %@ SENTBEFORE %@)", _imapDate (from, 0), _imapDate (to, 1)];
    }

  from = _dateFromString (theValue);
  if (!from)
    return nil;
  if ([theOperator isEqualToString: @">"])
    return [NSString stringWithFormat: @"SENTSINCE %@", _imapDate (from, 1)];
  if ([theOperator isEqualToString: @">="])
    return [NSString stringWithFormat: @"SENTSINCE %@", _imapDate (from, 0)];
  if ([theOperator isEqualToString: @"<"])
    return [NSString stringWithFormat: @"SENTBEFORE %@", _imapDate (from, 0)];
  if ([theOperator isEqualToString: @"<="])
    return [NSString stringWithFormat: @"SENTBEFORE %@", _imapDate (from, 1)];

  return [NSString stringWithFormat: @"SENTON %@", _imapDate (from, 0)];
}

// NO if the field isn't known. *theExpression stays nil for a known field that
// doesn't limit the search (such as kind:email).
- (BOOL) _expression: (NSString **) theExpression
            forField: (NSString *) theField
            operator: (NSString *) theOperator
               value: (NSString *) theValue
{
  NSString *field, *value;
  NSArray *keys;
  BOOL yes;

  field = [theField lowercaseString];
  value = [theValue lowercaseString];
  yes = [value isEqualToString: @"true"] || [value isEqualToString: @"yes"] || [value isEqualToString: @"1"];
  keys = nil;
  *theExpression = nil;

  if ([field isEqualToString: @"from"] || [field isEqualToString: @"to"] || [field isEqualToString: @"cc"] ||
      [field isEqualToString: @"bcc"] || [field isEqualToString: @"subject"])
    keys = [NSArray arrayWithObject: [field uppercaseString]];
  else if ([field isEqualToString: @"body"])
    keys = searchInBody ? [NSArray arrayWithObject: @"BODY"] : [self _textKeys];
  else if ([field isEqualToString: @"participants"])
    keys = [NSArray arrayWithObjects: @"FROM", @"TO", @"CC", @"BCC", nil];
  else if ([field isEqualToString: @"recipients"])
    keys = [NSArray arrayWithObjects: @"TO", @"CC", @"BCC", nil];

  if (keys)
    *theExpression = [self _expressionForKeys: keys  value: theValue];
  else if ([field isEqualToString: @"received"] || [field isEqualToString: @"sent"] || [field isEqualToString: @"date"])
    *theExpression = [self _expressionForDate: theValue  operator: theOperator];
  else if ([field isEqualToString: @"isread"] || [field isEqualToString: @"read"])
    *theExpression = yes ? @"SEEN" : @"UNSEEN";
  else if ([field isEqualToString: @"isflagged"] || [field isEqualToString: @"flagged"])
    *theExpression = yes ? @"FLAGGED" : @"UNFLAGGED";
  else if ([field isEqualToString: @"hasattachment"] || [field isEqualToString: @"hasattachments"])
    *theExpression = yes ? @"HEADER Content-Type \"multipart/mixed\"" : @"(NOT HEADER Content-Type \"multipart/mixed\")";
  else if (![field isEqualToString: @"kind"] && ![field isEqualToString: @"class"])
    return NO;

  return YES;
}

- (void) _skipSpaces
{
  NSCharacterSet *spaces;

  spaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
  while (pos < [query length] && [spaces characterIsMember: [query characterAtIndex: pos]])
    pos++;
}

// Reads the word at the current position if it is this operator
- (BOOL) _readOperator: (NSString *) theOperator
{
  NSUInteger end;
  unichar c;

  [self _skipSpaces];
  end = pos + [theOperator length];
  if (end > [query length] || ![[query substringWithRange: NSMakeRange (pos, [theOperator length])] isEqualToString: theOperator])
    return NO;
  if (end < [query length])
    {
      c = [query characterAtIndex: end];
      if (c != '(' && c != '"' && ![[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember: c])
        return NO;
    }
  pos = end;

  return YES;
}

// "several words" or everything up to a space or parenthesis
- (NSString *) _readValue
{
  NSRange range;
  NSUInteger start;
  NSString *value;
  unichar c;

  if (pos < [query length] && [query characterAtIndex: pos] == '"')
    {
      start = ++pos;
      range = [query rangeOfString: @"\""  options: 0  range: NSMakeRange (pos, [query length] - pos)];
      if (range.location == NSNotFound)
        range.location = [query length];
      value = [query substringWithRange: NSMakeRange (start, range.location - start)];
      pos = range.location < [query length] ? range.location + 1 : range.location;
      return value;
    }

  for (start = pos; pos < [query length]; pos++)
    {
      c = [query characterAtIndex: pos];
      if (c == '(' || c == ')' || c == '"' || [[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember: c])
        break;
    }

  return [query substringWithRange: NSMakeRange (start, pos - start)];
}

- (NSString *) _readTerm
{
  static NSString *operators[] = { @">=", @"<=", @":", @"=", @">", @"<" };
  NSString *field, *op, *value, *expression;
  NSUInteger start, end;
  unichar c;
  int i;

  // A field name: letters right before an operator
  start = pos;
  for (end = pos; end < [query length]; end++)
    {
      c = [query characterAtIndex: end];
      if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')))
        break;
    }
  if (end > start)
    for (i = 0; i < 6; i++)
      if (end + [operators[i] length] <= [query length] &&
          [[query substringWithRange: NSMakeRange (end, [operators[i] length])] isEqualToString: operators[i]])
        {
          field = [query substringWithRange: NSMakeRange (start, end - start)];
          op = operators[i];
          pos = end + [op length];
          value = [self _readValue];
          if ([self _expression: &expression  forField: field  operator: op  value: value])
            return expression;
          // Not a field, but text such as https://... or "Re:"
          return [self _expressionForKeys: [self _textKeys]
                                    value: [NSString stringWithFormat: @"%@%@%@", field, op, value]];
        }

  return [self _expressionForKeys: [self _textKeys]  value: [self _readValue]];
}

- (NSString *) _readUnary
{
  NSString *expression;
  BOOL not;

  not = [self _readOperator: @"NOT"];
  [self _skipSpaces];
  if (!not && pos + 1 < [query length] && [query characterAtIndex: pos] == '-' &&
      ![[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember: [query characterAtIndex: pos + 1]])
    {
      not = YES;
      pos++;
    }

  if (pos < [query length] && [query characterAtIndex: pos] == '(')
    {
      pos++;
      expression = nil;
      if (++depth <= FIND_MAX_DEPTH)
        expression = [self _readOr];
      else
        pos = [query length];
      depth--;
      [self _skipSpaces];
      if (pos < [query length] && [query characterAtIndex: pos] == ')')
        pos++;
    }
  else
    expression = [self _readTerm];

  if (not && expression)
    return [NSString stringWithFormat: @"(NOT %@)", expression];

  return expression;
}

- (NSString *) _readAnd
{
  NSMutableArray *expressions;
  NSString *expression;
  NSUInteger before;

  expressions = [NSMutableArray array];
  while (YES)
    {
      [self _skipSpaces];
      if (pos >= [query length] || [query characterAtIndex: pos] == ')')
        break;
      before = pos;
      if ([self _readOperator: @"OR"])
        {
          pos = before;
          break;
        }
      [self _readOperator: @"AND"];
      if ((expression = [self _readUnary]))
        [expressions addObject: expression];
      if (pos == before)
        pos++;
    }

  return _combined (expressions, NO);
}

- (NSString *) _readOr
{
  NSMutableArray *expressions;
  NSString *expression;

  expressions = [NSMutableArray array];
  do
    if ((expression = [self _readAnd]))
      [expressions addObject: expression];
  while ([self _readOperator: @"OR"]);

  // The phone asks for: to:"abc" OR cc:"abc" OR from:"abc" OR subject:"abc" OR "abc".
  // TEXT covers the headers as well, and one search is faster than five.
  if (searchInBody)
    [self _removeCoveredByText: expressions];

  return _combined (expressions, YES);
}

- (void) _removeCoveredByText: (NSMutableArray *) theExpressions
{
  static NSString *keys[] = { @"FROM ", @"TO ", @"CC ", @"BCC ", @"SUBJECT ", @"BODY " };
  NSMutableArray *covered;
  NSString *expression, *s;
  int i, j;

  covered = [NSMutableArray array];
  for (i = 0; i < [theExpressions count]; i++)
    {
      expression = [theExpressions objectAtIndex: i];
      // Only plain terms: KEY "value", or (KEY "value" KEY "value")
      for (j = 0; j < 6; j++)
        {
          s = nil;
          if ([expression hasPrefix: keys[j]])
            s = [@"TEXT " stringByAppendingString: [expression substringFromIndex: [keys[j] length]]];
          else if ([expression hasPrefix: [@"(" stringByAppendingString: keys[j]]])
            s = [expression stringByReplacingOccurrencesOfString: keys[j]  withString: @"TEXT "];
          if (s && [theExpressions containsObject: s])
            [covered addObject: expression];
        }
    }
  [theExpressions removeObjectsInArray: covered];
}

- (NSString *) expression
{
  NSMutableArray *expressions;
  NSString *expression;

  expressions = [NSMutableArray array];
  while (pos < [query length])
    {
      if ((expression = [self _readOr]))
        [expressions addObject: expression];
      if (pos < [query length]) // a closing parenthesis without an opening one
        pos++;
    }

  return _combined (expressions, NO);
}

+ (NSString *) imapSearchFromQuery: (NSString *) theQuery
                      searchInBody: (BOOL) theSearchInBody
{
  SOGoEASFindQuery *reader;
  NSMutableString *s;
  NSString *expression;
  NSRange range;

  s = [NSMutableString stringWithString: theQuery ? theQuery : (NSString *) @""];
  if ([s length] > FIND_MAX_QUERY)
    [s setString: [s substringToIndex: FIND_MAX_QUERY]];

  // A line break would end the IMAP command
  while ((range = [s rangeOfCharacterFromSet: [NSCharacterSet controlCharacterSet]]).location != NSNotFound)
    [s replaceCharactersInRange: range  withString: @" "];

  // Quotes that the phone's keyboard makes
  [s replaceOccurrencesOfString: [NSString stringWithUTF8String: "\xE2\x80\x9C"]  withString: @"\""  options: 0  range: NSMakeRange (0, [s length])];
  [s replaceOccurrencesOfString: [NSString stringWithUTF8String: "\xE2\x80\x9D"]  withString: @"\""  options: 0  range: NSMakeRange (0, [s length])];

  reader = [[self alloc] initWithQuery: s  searchInBody: theSearchInBody];
  expression = [reader expression];
  [reader release];

  return expression;
}

@end

//
// The command
//
@implementation SOGoActiveSyncDispatcher (Find)

- (void) _findResponse: (WOResponse *) theResponse
                status: (int) theStatus
{
  SOGoEASFindWriter *writer;

  writer = [[[SOGoEASFindWriter alloc] init] autorelease];
  [writer open: FindFind];
  [writer write: FindStatus  integer: theStatus];
  [writer close];
  [theResponse setContent: [writer data]];
}

// The mail folders this device knows, by the ids it got from FolderSync
- (NSArray *) _findAllCollectionIds
{
  SOGoCacheGCSObject *o;
  NSMutableArray *collectionIds;
  NSArray *entries;
  NSString *prefix, *entry;
  int i;

  o = [SOGoCacheGCSObject objectWithName: @"0"  inContainer: nil];
  [o setObjectType: ActiveSyncFolderCacheObject];
  [o setTableUrl: [self folderTableURL]];

  collectionIds = [NSMutableArray array];
  entries = [o cacheEntriesForDeviceId: [context objectForKey: @"DeviceId"]  newerThanVersion: -1];
  prefix = [NSString stringWithFormat: @"/%@+folder", [context objectForKey: @"DeviceId"]];

  for (i = 0; i < [entries count]; i++)
    {
      entry = [entries objectAtIndex: i];
      if ([entry hasPrefix: prefix])
        [collectionIds addObject: [[NSString stringWithFormat: @"mail/%@", [entry substringFromIndex: [prefix length]]] stringByEscapingURL]];
    }

  return collectionIds;
}

// nil if it isn't a mail folder or doesn't exist anymore
- (SOGoMailFolder *) _findFolderWithCollectionId: (NSString *) theCollectionId
                                       inAccount: (SOGoMailAccount *) theAccount
{
  SOGoMicrosoftActiveSyncFolderType folderType;
  NSString *name;
  id folder;

  name = [theCollectionId realCollectionIdWithFolderType: &folderType];
  if (folderType != ActiveSyncMailFolder || ![name length])
    return nil;

  // -globallyUniqueIDToIMAPFolderName: raises an exception for unknown folders
  folder = nil;
  NS_DURING
    {
      name = [self globallyUniqueIDToIMAPFolderName: name  type: folderType];
      if ([name length])
        folder = [theAccount lookupName: [NSString stringWithFormat: @"folder%@", name]
                              inContext: context
                                acquire: NO];
    }
  NS_HANDLER
    {
      folder = nil;
    }
  NS_ENDHANDLER;

  return [folder isKindOfClass: [SOGoMailFolder class]] ? folder : nil;
}

// The asked folders and, with DeepTraversal, the folders below them
- (NSArray *) _findCollectionIds: (NSArray *) theCollectionIds
                  withSubfolders: (BOOL) withSubfolders
                       inAccount: (SOGoMailAccount *) theAccount
{
  NSMutableArray *collectionIds;
  NSArray *all;
  NSString *parent, *name;
  int i, j;

  if (!withSubfolders)
    return theCollectionIds;

  collectionIds = [NSMutableArray arrayWithArray: theCollectionIds];
  all = [self _findAllCollectionIds];
  for (i = 0; i < [theCollectionIds count]; i++)
    {
      parent = [[self _findFolderWithCollectionId: [theCollectionIds objectAtIndex: i]  inAccount: theAccount] relativeImap4Name];
      if (![parent length])
        continue;
      parent = [parent stringByAppendingString: @"/"];
      for (j = 0; j < [all count]; j++)
        {
          name = [[self _findFolderWithCollectionId: [all objectAtIndex: j]  inAccount: theAccount] relativeImap4Name];
          if ([name hasPrefix: parent] && ![collectionIds containsObject: [all objectAtIndex: j]])
            [collectionIds addObject: [all objectAtIndex: j]];
        }
    }

  return collectionIds;
}

// UIDs with their dates, newest first: only the theCount first ones
- (NSArray *) _findDatedUIDs: (NSArray *) theUIDs
                       count: (NSUInteger) theCount
                    inFolder: (SOGoMailFolder *) theFolder
{
  NSMutableDictionary *dates;
  NSMutableArray *result;
  NSArray *uids, *fetched;
  NSDictionary *infos;
  NSCalendarDate *date;
  id uid;
  int i;

  uids = [theUIDs count] > theCount ? [theUIDs subarrayWithRange: NSMakeRange (0, theCount)] : theUIDs;
  infos = (NSDictionary *) [theFolder fetchUIDs: uids  parts: [NSArray arrayWithObjects: @"UID", @"ENVELOPE", nil]];
  fetched = [infos objectForKey: @"fetch"];
  dates = [NSMutableDictionary dictionary];
  for (i = 0; i < [fetched count]; i++)
    {
      date = [[[fetched objectAtIndex: i] objectForKey: @"envelope"] date];
      uid = [[fetched objectAtIndex: i] objectForKey: @"uid"];
      if (date && uid)
        [dates setObject: date  forKey: [uid stringValue]];
    }

  result = [NSMutableArray array];
  for (i = 0; i < [uids count]; i++)
    {
      uid = [[uids objectAtIndex: i] stringValue];
      date = [dates objectForKey: uid];
      [result addObject: [NSArray arrayWithObjects: uid, date ? date : (NSCalendarDate *) [NSCalendarDate distantPast], nil]];
    }

  return result;
}

- (NSString *) _findPreviewOfMail: (SOGoMailObject *) theMail
{
  unichar preview[FIND_PREVIEW_LENGTH];
  NSCharacterSet *spaces;
  NSString *text;
  NSData *d;
  NSUInteger i, length, count;
  unichar c;
  int nativeType;

  nativeType = 1;
  d = [theMail _preferredBodyDataUsingType: 1  mimeSupport: 0  nativeType: &nativeType];
  if (![d length])
    return nil;

  text = [[[NSString alloc] initWithData: d  encoding: NSUTF8StringEncoding] autorelease];
  spaces = [NSCharacterSet whitespaceAndNewlineCharacterSet];
  length = [text length];
  for (i = 0, count = 0; i < length && count < FIND_PREVIEW_LENGTH; i++)
    {
      c = [text characterAtIndex: i];
      if (c < 0x20 || [spaces characterIsMember: c])
        c = ' ';
      if (c != ' ' || (count && preview[count - 1] != ' '))
        preview[count++] = c;
    }

  // Not half of a character that needs two units, such as an emoji
  if (count && (preview[count - 1] & 0xFC00) == 0xD800)
    count--;

  return [NSString stringWithCharacters: preview  length: count];
}

- (int) _findImportanceOfMail: (SOGoMailObject *) theMail
{
  NSString *s;
  id value;

  value = [[theMail mailHeaders] objectForKey: @"x-priority"];
  s = [value isKindOfClass: [NSArray class]] ? [value lastObject] : value;
  if (s)
    {
      if ([s hasPrefix: @"1"] || [s hasPrefix: @"2"])
        return 2;
      if ([s hasPrefix: @"4"] || [s hasPrefix: @"5"])
        return 0;
      return 1;
    }

  value = [[theMail mailHeaders] objectForKey: @"importance"];
  s = [([value isKindOfClass: [NSArray class]] ? [value lastObject] : value) lowercaseString];
  if ([s hasPrefix: @"high"])
    return 2;
  if ([s hasPrefix: @"low"])
    return 0;

  return 1;
}

- (void) _findWriteMail: (SOGoMailObject *) theMail
           collectionId: (NSString *) theCollectionId
            withPreview: (BOOL) withPreview
                     to: (SOGoEASFindWriter *) theWriter
{
  NSCalendarDate *date;

  [theWriter open: FindResult];
  [theWriter write: AirSyncClass  text: @"Email"];
  [theWriter write: AirSyncServerId  text: [theMail nameInContainer]];
  [theWriter write: AirSyncCollectionId  text: theCollectionId];
  [theWriter open: FindProperties];
  [theWriter write: EmailSubject  text: [theMail decodedSubject]];
  // Without a Date header the current time, as in the answers to Sync
  date = [theMail date];
  if (!date)
    date = [NSCalendarDate date];
  [theWriter write: EmailDateReceived  text: [date activeSyncRepresentationInContext: context]];
  [theWriter write: EmailDisplayTo  text: [theMail _personalNameFrom: [[theMail envelope] to]]];
  [theWriter write: FindDisplayCc  text: [theMail _personalNameFrom: [[theMail envelope] cc]]];
  [theWriter write: EmailImportance  integer: [self _findImportanceOfMail: theMail]];
  [theWriter write: EmailRead  integer: [theMail read] ? 1 : 0];
  [theWriter write: Email2IsDraft  integer: [[[theMail fetchCoreInfos] objectForKey: @"flags"] containsObject: @"draft"] ? 1 : 0];
  if (withPreview)
    [theWriter write: FindPreview  text: [self _findPreviewOfMail: theMail]];
  [theWriter write: FindHasAttachments  integer: [[theMail fetchFileAttachmentKeys] count] ? 1 : 0];
  [theWriter write: EmailFrom  text: [theMail _emailAddressesFrom: [[theMail envelope] from]]];
  [theWriter close];
  [theWriter close];
}

- (void) processFindWithData: (NSData *) theData
                  inResponse: (WOResponse *) theResponse
{
  NSMutableDictionary *mails, *keys;
  NSMutableArray *collections, *hits, *page;
  NSArray *collectionIds, *uids, *hit, *best, *range;
  NSDictionary *elements;
  NSAutoreleasePool *pool;
  NSString *collectionId, *search, *freeText;
  NSDate *start;
  SOGoEASFindWriter *writer;
  SOGoEASFindQualifier *qualifier;
  SOGoMailAccounts *accounts;
  SOGoMailAccount *account;
  SOGoMailFolder *folder;
  SOGoMailObject *mail;
  NSUInteger *next;
  int i, j, first, last, total, count, bestIndex, failed;

  start = [NSDate date];

  elements = _elementsFromWBXML (theData);
  if (!elements)
    {
      [self errorWithFormat: @"EAS - Find: can't read the request (%d bytes)", (int) [theData length]];
      [self _findResponse: theResponse  status: FIND_STATUS_INVALID_REQUEST];
      return;
    }

  // The address list has its own criterion. Clients search it with the Search command.
  if (![elements objectForKey: [NSNumber numberWithInt: FindMailBoxSearchCriterion]])
    {
      [theResponse setStatus: 501];
      return;
    }

  // Range: first and last result, counted from 0
  first = 0;
  last = FIND_DEFAULT_PAGE - 1;
  range = [_firstText (elements, FindRange) componentsSeparatedByString: @"-"];
  if ([range count] == 2)
    {
      first = [[range objectAtIndex: 0] intValue];
      last = [[range objectAtIndex: 1] intValue];
    }
  if (first < 0 || first > FIND_MAX_OFFSET || last < first)
    {
      [self _findResponse: theResponse  status: FIND_STATUS_INVALID_REQUEST];
      return;
    }
  if (last - first >= FIND_MAX_PAGE)
    last = first + FIND_MAX_PAGE - 1;

  freeText = _firstText (elements, FindFreeText);
  search = [SOGoEASFindQuery imapSearchFromQuery: freeText
                                    searchInBody: [[SOGoSystemDefaults sharedSystemDefaults] easSearchInBody]];

  if (debugOn)
    [self logWithFormat: @"EAS - Find for device %@: query %@, IMAP search %@, range %d-%d",
          [context objectForKey: @"DeviceId"], freeText, search, first, last];

  accounts = [[[context activeUser] homeFolderInContext: context] lookupName: @"Mail"  inContext: context  acquire: NO];
  if ([accounts isKindOfClass: [NSException class]])
    {
      [theResponse setStatus: 403];
      return;
    }
  account = [accounts lookupName: @"0"  inContext: context  acquire: NO];

  collectionId = _firstText (elements, AirSyncCollectionId);
  if (![collectionId length] || [collectionId isEqualToString: @"0"])
    collectionIds = [self _findAllCollectionIds];
  else
    collectionIds = [self _findCollectionIds: [elements objectForKey: [NSNumber numberWithInt: AirSyncCollectionId]]
                              withSubfolders: [elements objectForKey: [NSNumber numberWithInt: FindDeepTraversal]] != nil
                                   inAccount: account];

  // Search each folder. The server sorts by arrival: sorting by the Date header
  // must open every found mail once, which takes long in a large folder.
  collections = [NSMutableArray array];
  hits = [NSMutableArray array];
  total = 0;
  failed = 0;
  if (search)
    {
      qualifier = [[[SOGoEASFindQualifier alloc] initWithExpression: [NSString stringWithFormat: @"(UNDELETED %@)", search]] autorelease];
      for (i = 0; i < [collectionIds count]; i++)
        {
          collectionId = [collectionIds objectAtIndex: i];
          folder = [self _findFolderWithCollectionId: collectionId  inAccount: account];
          if (!folder)
            continue;
          uids = [folder fetchUIDsMatchingQualifier: qualifier
                                       sortOrdering: @"REVERSE ARRIVAL"
                                           threaded: NO];
          if (![uids isKindOfClass: [NSArray class]])
            {
              failed++;
              continue;
            }
          if (![uids count])
            continue;
          total += [uids count];
          [collections addObject: [NSArray arrayWithObjects: collectionId, folder, nil]];
          [hits addObject: uids];
        }
    }

  if (failed)
    [self errorWithFormat: @"EAS - Find: %d of %d folders could not be searched", failed, (int) [collectionIds count]];
  if (failed && ![hits count])
    {
      [self _findResponse: theResponse  status: FIND_STATUS_SERVER_ERROR];
      return;
    }

  // Merge the folders by date and keep the asked range
  if ([hits count] > 1)
    for (i = 0; i < [hits count]; i++)
      [hits replaceObjectAtIndex: i
                      withObject: [self _findDatedUIDs: [hits objectAtIndex: i]
                                                 count: last + 1
                                              inFolder: [[collections objectAtIndex: i] objectAtIndex: 1]]];

  page = [NSMutableArray array];
  keys = [NSMutableDictionary dictionary];
  next = calloc ([hits count] + 1, sizeof (NSUInteger));
  for (count = 0; count <= last && count < total; count++)
    {
      best = nil;
      bestIndex = -1;
      for (i = 0; i < [hits count]; i++)
        {
          uids = [hits objectAtIndex: i];
          if (next[i] >= [uids count])
            continue;
          if ([hits count] == 1)
            hit = [NSArray arrayWithObject: [[uids objectAtIndex: next[i]] stringValue]];
          else
            hit = [uids objectAtIndex: next[i]];
          if (!best || [[hit objectAtIndex: 1] compare: [best objectAtIndex: 1]] == NSOrderedDescending)
            {
              best = hit;
              bestIndex = i;
            }
        }
      if (!best)
        break;
      next[bestIndex]++;
      if (count >= first)
        {
          NSNumber *index;

          index = [NSNumber numberWithInt: bestIndex];
          [page addObject: [NSArray arrayWithObjects: index, [best objectAtIndex: 0], nil]];
          if (![keys objectForKey: index])
            [keys setObject: [NSMutableArray array]  forKey: index];
          [[keys objectForKey: index] addObject: [best objectAtIndex: 0]];
        }
    }
  free (next);

  // Load the mails of the page, one request per folder
  mails = [NSMutableDictionary dictionary];
  for (i = 0; i < [hits count]; i++)
    {
      uids = [keys objectForKey: [NSNumber numberWithInt: i]];
      if (![uids count])
        continue;
      folder = [[collections objectAtIndex: i] objectAtIndex: 1];
      [folder prefetchCoreInfosForMessageKeys: uids];
      for (j = 0; j < [uids count]; j++)
        {
          mail = [folder lookupName: [uids objectAtIndex: j]  inContext: context  acquire: NO];
          // A mail can be deleted between the search and this step
          if ([mail isKindOfClass: [SOGoMailObject class]] && [mail envelope])
            [mails setObject: mail  forKey: [NSString stringWithFormat: @"%d/%@", i, [uids objectAtIndex: j]]];
        }
    }

  writer = [[[SOGoEASFindWriter alloc] init] autorelease];
  [writer open: FindFind];
  [writer write: FindStatus  integer: FIND_STATUS_SUCCESS];
  [writer open: FindResponse];
  [writer write: ItemOperationsStore  text: @"Mailbox"];
  [writer write: FindStatus  integer: FIND_STATUS_SUCCESS];

  count = 0;
  for (i = 0; i < [page count]; i++)
    {
      hit = [page objectAtIndex: i];
      mail = [mails objectForKey: [NSString stringWithFormat: @"%@/%@", [hit objectAtIndex: 0], [hit objectAtIndex: 1]]];
      if (!mail)
        continue;
      pool = [[NSAutoreleasePool alloc] init];
      [self _findWriteMail: mail
              collectionId: [[collections objectAtIndex: [[hit objectAtIndex: 0] intValue]] objectAtIndex: 0]
               withPreview: -[start timeIntervalSinceNow] < FIND_PREVIEW_SECONDS
                        to: writer];
      [pool release];
      count++;
    }

  if (count)
    [writer write: FindRange  text: [NSString stringWithFormat: @"%d-%d", first, first + count - 1]];
  [writer write: FindTotal  integer: total];
  [writer close];
  [writer close];

  [theResponse setContent: [writer data]];

  if (debugOn)
    [self logWithFormat: @"EAS - Find for device %@: %d of %d results from %d folders in %.2f s",
          [context objectForKey: @"DeviceId"], count, total, (int) [collectionIds count], -[start timeIntervalSinceNow]];
}

@end
