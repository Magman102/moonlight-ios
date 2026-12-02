//
//  PCRemote.m
//  Moonlight
//

#import "PCRemote.h"
#import "HttpManager.h"
#import "StreamConfiguration.h"

#include <Limelight.h>

static NSString* const PCRemoteTokenKeyPrefix = @"pcremote.companionToken.";
static NSString* const PCRemotePortKey = @"pcremote.companionPort";
static const NSInteger PCRemoteDefaultPort = 47900;
static const NSUInteger PCRemoteChunkSize = 8 * 1024 * 1024;

static NSString* PCRemoteUnreachableMessage(void) {
    return @"Couldn't reach PC Remote Companion on your PC. Check that Tailscale is on, the PC is awake, and the companion is installed.";
}

#pragma mark - Companion client

NSString* const PCRemoteYUV444Key = @"pcremote.yuv444";

@implementation PCRemoteCompanion

+ (NSString*)hostnameFromAddress:(NSString*)address {
    if ([address hasPrefix:@"["]) {
        NSRange end = [address rangeOfString:@"]"];
        if (end.location != NSNotFound) {
            return [address substringWithRange:NSMakeRange(1, end.location - 1)];
        }
    }
    NSArray* parts = [address componentsSeparatedByString:@":"];
    if (parts.count == 2) {
        return parts[0];
    }
    return address;
}

- (instancetype)initWithAddress:(NSString*)address {
    self = [super init];
    if (self) {
        _host = [PCRemoteCompanion hostnameFromAddress:address];
    }
    return self;
}

- (NSString*)tokenKey {
    return [PCRemoteTokenKeyPrefix stringByAppendingString:_host];
}

- (NSString*)token {
    return [[NSUserDefaults standardUserDefaults] stringForKey:[self tokenKey]];
}

- (BOOL)hasToken {
    return [self token].length > 0;
}

- (void)setToken:(NSString*)token {
    NSString* trimmed = [token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length > 0) {
        [[NSUserDefaults standardUserDefaults] setObject:trimmed forKey:[self tokenKey]];
    } else {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:[self tokenKey]];
    }
}

- (NSMutableURLRequest*)requestWithMethod:(NSString*)method
                                     path:(NSString*)path
                                    query:(NSDictionary<NSString*, NSString*>*)query {
    NSInteger port = [[NSUserDefaults standardUserDefaults] integerForKey:PCRemotePortKey];
    if (port <= 0) {
        port = PCRemoteDefaultPort;
    }
    NSURLComponents* components = [[NSURLComponents alloc] init];
    components.scheme = @"http";
    components.host = _host;
    components.port = @(port);
    components.path = path;
    if (query.count > 0) {
        NSMutableArray* items = [[NSMutableArray alloc] init];
        for (NSString* key in query) {
            [items addObject:[NSURLQueryItem queryItemWithName:key value:query[key]]];
        }
        components.queryItems = items;
    }
    NSMutableURLRequest* request = [NSMutableURLRequest requestWithURL:components.URL];
    request.HTTPMethod = method;
    request.timeoutInterval = 15;
    NSString* token = [self token];
    if (token) {
        [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    }
    return request;
}

- (NSString*)errorForStatus:(NSInteger)status json:(NSDictionary*)json networkError:(NSError*)error {
    if (error != nil) {
        return PCRemoteUnreachableMessage();
    }
    if (status == 401) {
        [self setToken:nil];
        return @"The PC didn't accept the companion code. Run PC Remote Setup on the PC again to see it, then enter it again.";
    }
    if (status >= 400 || status == 0) {
        NSString* message = [json isKindOfClass:[NSDictionary class]] ? json[@"error"] : nil;
        return message.length > 0 ? message : [NSString stringWithFormat:@"The PC answered with error %ld.", (long)status];
    }
    return nil;
}

- (void)sendRequest:(NSURLRequest*)request completion:(PCRemoteJSONHandler)completion {
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse*)response).statusCode : 0;
        NSDictionary* json = nil;
        if (data.length > 0) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([parsed isKindOfClass:[NSDictionary class]]) {
                json = parsed;
            }
        }
        NSString* message = [self errorForStatus:status json:json networkError:error];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(message == nil ? json : nil, message);
        });
    }] resume];
}

- (void)getJSON:(NSString*)path query:(NSDictionary<NSString*, NSString*>*)query completion:(PCRemoteJSONHandler)completion {
    [self sendRequest:[self requestWithMethod:@"GET" path:path query:query] completion:completion];
}

- (NSInteger)sendSynchronously:(NSURLRequest*)request json:(NSDictionary**)json {
    __block NSInteger status = 0;
    __block NSDictionary* result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
        if (error == nil && [response isKindOfClass:[NSHTTPURLResponse class]]) {
            status = ((NSHTTPURLResponse*)response).statusCode;
            if (data.length > 0) {
                id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([parsed isKindOfClass:[NSDictionary class]]) {
                    result = parsed;
                }
            }
        }
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (json) {
        *json = result;
    }
    return status;
}

@end

#pragma mark - Files browser

@interface PCRemoteFilesViewController : UITableViewController <UIDocumentPickerDelegate>
- (instancetype)initWithCompanion:(PCRemoteCompanion*)companion root:(nullable NSString*)root path:(NSString*)path;
@end

@implementation PCRemoteFilesViewController {
    PCRemoteCompanion* _companion;
    NSString* _root;
    NSString* _path;
    NSArray<NSDictionary*>* _entries;
    NSString* _loadError;
    UIAlertController* _progressAlert;
    NSTimer* _progressTimer;
    BOOL _cancelled;
}

- (instancetype)initWithCompanion:(PCRemoteCompanion*)companion root:(NSString*)root path:(NSString*)path {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _companion = companion;
        _root = root;
        _path = path ?: @"";
        _entries = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (_root == nil) {
        self.title = @"Files on PC";
    } else if (_path.length == 0) {
        self.title = _root;
    } else {
        self.title = _path.lastPathComponent;
    }
    
    NSMutableArray* items = [[NSMutableArray alloc] init];
    [items addObject:[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(donePressed)]];
    if (_root != nil) {
        __weak PCRemoteFilesViewController* weakSelf = self;
        UIMenu* addMenu = [UIMenu menuWithTitle:@"" children:@[
            [UIAction actionWithTitle:@"Upload from phone" image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil handler:^(__kindof UIAction* action) {
                [weakSelf pickFileToUpload];
            }],
            [UIAction actionWithTitle:@"New folder" image:[UIImage systemImageNamed:@"folder.badge.plus"] identifier:nil handler:^(__kindof UIAction* action) {
                [weakSelf askForNewFolder];
            }],
        ]];
        UIBarButtonItem* add = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"plus"]
                                                                style:UIBarButtonItemStylePlain
                                                               target:nil
                                                               action:nil];
        add.menu = addMenu;
        [items addObject:add];
    }
    self.navigationItem.rightBarButtonItems = items;
    
    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(reload) forControlEvents:UIControlEventValueChanged];
    [self reload];
}

- (void)donePressed {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (NSString*)childPath:(NSString*)name {
    return _path.length == 0 ? name : [NSString stringWithFormat:@"%@/%@", _path, name];
}

- (void)reload {
    PCRemoteJSONHandler handler = ^(NSDictionary* json, NSString* error) {
        [self.refreshControl endRefreshing];
        self->_loadError = error;
        if (json) {
            id list = self->_root == nil ? json[@"roots"] : json[@"entries"];
            self->_entries = [list isKindOfClass:[NSArray class]] ? list : @[];
        }
        [self.tableView reloadData];
    };
    if (_root == nil) {
        [_companion getJSON:@"/api/v1/roots" query:nil completion:handler];
    } else {
        [_companion getJSON:@"/api/v1/files" query:@{@"root": _root, @"path": _path} completion:handler];
    }
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    return _loadError != nil ? 1 : _entries.count;
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
    if (_loadError == nil && _entries.count == 0) {
        return @"This folder is empty.";
    }
    return nil;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:@"entry"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"entry"];
    }
    if (_loadError != nil) {
        cell.textLabel.text = _loadError;
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.text = @"Pull down to try again";
        cell.imageView.image = [UIImage systemImageNamed:@"exclamationmark.triangle"];
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    NSDictionary* entry = _entries[indexPath.row];
    BOOL isDir = _root == nil || [entry[@"dir"] boolValue];
    cell.textLabel.text = entry[@"name"];
    cell.textLabel.numberOfLines = 1;
    cell.imageView.image = [UIImage systemImageNamed:isDir ? @"folder" : @"doc"];
    cell.accessoryType = isDir ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    if (isDir) {
        cell.detailTextLabel.text = nil;
    } else {
        cell.detailTextLabel.text = [NSByteCountFormatter stringFromByteCount:[entry[@"size"] longLongValue]
                                                                countStyle:NSByteCountFormatterCountStyleFile];
    }
    return cell;
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_loadError != nil) {
        [self reload];
        return;
    }
    NSDictionary* entry = _entries[indexPath.row];
    NSString* name = entry[@"name"];
    if (_root == nil) {
        [self.navigationController pushViewController:[[PCRemoteFilesViewController alloc] initWithCompanion:_companion root:name path:@""] animated:YES];
    } else if ([entry[@"dir"] boolValue]) {
        [self.navigationController pushViewController:[[PCRemoteFilesViewController alloc] initWithCompanion:_companion root:_root path:[self childPath:name]] animated:YES];
    } else {
        [self download:name fromCell:[tableView cellForRowAtIndexPath:indexPath]];
    }
}

#pragma mark Progress

- (void)showProgress:(NSString*)title progress:(NSProgress*)progress onCancel:(void (^)(void))onCancel {
    _cancelled = NO;
    _progressAlert = [UIAlertController alertControllerWithTitle:title message:@"Starting…" preferredStyle:UIAlertControllerStyleAlert];
    [_progressAlert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction* action) {
        self->_cancelled = YES;
        [self->_progressTimer invalidate];
        self->_progressAlert = nil;
        if (onCancel) {
            onCancel();
        }
    }]];
    [self presentViewController:_progressAlert animated:YES completion:nil];
    _progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer* timer) {
        if (progress.totalUnitCount > 0) {
            self->_progressAlert.message = [NSString stringWithFormat:@"%d%% of %@",
                                            (int)(progress.fractionCompleted * 100),
                                            [NSByteCountFormatter stringFromByteCount:progress.totalUnitCount countStyle:NSByteCountFormatterCountStyleFile]];
        }
    }];
}

- (void)hideProgress:(void (^)(void))then {
    [_progressTimer invalidate];
    _progressTimer = nil;
    if (_progressAlert != nil) {
        UIAlertController* alert = _progressAlert;
        _progressAlert = nil;
        [alert dismissViewControllerAnimated:YES completion:then];
    } else if (then) {
        then();
    }
}

#pragma mark Download

- (void)download:(NSString*)name fromCell:(UITableViewCell*)cell {
    NSURLRequest* request = [_companion requestWithMethod:@"GET" path:@"/api/v1/files/download"
                                                    query:@{@"root": _root, @"path": [self childPath:name]}];
    NSMutableURLRequest* longRequest = [request mutableCopy];
    longRequest.timeoutInterval = 60;
    
    __block NSURLSessionDownloadTask* task;
    task = [[NSURLSession sharedSession] downloadTaskWithRequest:longRequest completionHandler:^(NSURL* location, NSURLResponse* response, NSError* error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse*)response).statusCode : 0;
        NSURL* saved = nil;
        if (error == nil && status == 200 && location != nil) {
            NSURL* dir = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:[NSUUID UUID].UUIDString isDirectory:YES];
            [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
            saved = [dir URLByAppendingPathComponent:name];
            if (![NSFileManager.defaultManager moveItemAtURL:location toURL:saved error:nil]) {
                saved = nil;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideProgress:^{
                if (self->_cancelled) {
                    return;
                }
                if (saved == nil) {
                    NSString* message = error != nil ? PCRemoteUnreachableMessage() : [NSString stringWithFormat:@"The download failed (error %ld).", (long)status];
                    [PCRemoteUI showMessage:message title:@"Download failed" from:self];
                    return;
                }
                UIActivityViewController* share = [[UIActivityViewController alloc] initWithActivityItems:@[saved] applicationActivities:nil];
                share.popoverPresentationController.sourceView = cell;
                share.popoverPresentationController.sourceRect = cell.bounds;
                [self presentViewController:share animated:YES completion:nil];
            }];
        });
    }];
    [self showProgress:[NSString stringWithFormat:@"Downloading %@", name] progress:task.progress onCancel:^{
        [task cancel];
    }];
    [task resume];
}

#pragma mark Upload

- (void)pickFileToUpload {
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.item"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
    if (urls.count == 0) {
        return;
    }
    NSProgress* progress = [NSProgress progressWithTotalUnitCount:0];
    for (NSURL* url in urls) {
        NSNumber* size = nil;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        progress.totalUnitCount += size.longLongValue;
    }
    NSString* title = urls.count == 1 ? [NSString stringWithFormat:@"Uploading %@", urls[0].lastPathComponent]
                                      : [NSString stringWithFormat:@"Uploading %lu files", (unsigned long)urls.count];
    [self showProgress:title progress:progress onCancel:nil];
    
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString* failure = nil;
        for (NSURL* url in urls) {
            failure = [self uploadFile:url progress:progress];
            if (failure != nil || self->_cancelled) {
                break;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hideProgress:^{
                if (failure != nil && !self->_cancelled) {
                    [PCRemoteUI showMessage:failure title:@"Upload stopped" from:self];
                }
                [self reload];
            }];
        });
    });
}

// Runs on a background thread. Resumes where the PC left off, so a dropped
// connection only costs the current chunk. Returns an error message or nil.
- (NSString*)uploadFile:(NSURL*)url progress:(NSProgress*)progress {
    NSString* name = url.lastPathComponent;
    NSDictionary* target = @{@"root": _root, @"path": [self childPath:name]};
    NSFileHandle* file = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    if (file == nil) {
        return [NSString stringWithFormat:@"Couldn't read %@ on this phone.", name];
    }
    unsigned long long size = [file seekToEndOfFile];
    int64_t baseline = progress.completedUnitCount;
    
    NSDictionary* json = nil;
    NSInteger status = [_companion sendSynchronously:[_companion requestWithMethod:@"GET" path:@"/api/v1/files/upload" query:target] json:&json];
    if (status != 200) {
        [file closeFile];
        return status == 0 ? PCRemoteUnreachableMessage() : (json[@"error"] ?: @"The PC refused the upload.");
    }
    unsigned long long offset = [json[@"received"] unsignedLongLongValue];
    if (offset > size) {
        offset = 0;
    }
    
    int retries = 0;
    while (offset < size && !_cancelled) {
        [file seekToFileOffset:offset];
        NSData* chunk = [file readDataOfLength:PCRemoteChunkSize];
        NSMutableDictionary* query = [target mutableCopy];
        query[@"offset"] = [NSString stringWithFormat:@"%llu", offset];
        NSMutableURLRequest* put = [_companion requestWithMethod:@"PUT" path:@"/api/v1/files/upload" query:query];
        put.HTTPBody = chunk;
        put.timeoutInterval = 120;
        status = [_companion sendSynchronously:put json:&json];
        if (status == 200) {
            offset = [json[@"received"] unsignedLongLongValue];
            progress.completedUnitCount = baseline + (int64_t)offset;
            retries = 0;
            continue;
        }
        if (status == 409) {
            [file closeFile];
            return [NSString stringWithFormat:@"%@ already exists on the PC.", name];
        }
        if (++retries > 5) {
            [file closeFile];
            return status == 0 ? PCRemoteUnreachableMessage() : (json[@"error"] ?: @"The PC stopped accepting the upload.");
        }
        // Ask the PC how much it has and carry on from there
        [NSThread sleepForTimeInterval:2.0];
        if ([_companion sendSynchronously:[_companion requestWithMethod:@"GET" path:@"/api/v1/files/upload" query:target] json:&json] == 200) {
            offset = [json[@"received"] unsignedLongLongValue];
        }
    }
    [file closeFile];
    if (_cancelled) {
        return nil;
    }
    
    NSMutableDictionary* query = [target mutableCopy];
    query[@"finish"] = @"1";
    status = [_companion sendSynchronously:[_companion requestWithMethod:@"POST" path:@"/api/v1/files/upload" query:query] json:&json];
    if (status != 200) {
        return status == 0 ? PCRemoteUnreachableMessage() : (json[@"error"] ?: @"The PC couldn't finish saving the file.");
    }
    progress.completedUnitCount = baseline + (int64_t)size;
    return nil;
}

#pragma mark New folder

- (void)askForNewFolder {
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"New folder" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField* field) {
        field.placeholder = @"Folder name";
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Create" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action) {
        NSString* name = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (name.length == 0) {
            return;
        }
        NSURLRequest* request = [self->_companion requestWithMethod:@"POST" path:@"/api/v1/files/mkdir"
                                                              query:@{@"root": self->_root, @"path": [self childPath:name]}];
        [self->_companion sendRequest:request completion:^(NSDictionary* json, NSString* error) {
            if (error) {
                [PCRemoteUI showMessage:error title:@"Couldn't create the folder" from:self];
            }
            [self reload];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - UI helpers

@implementation PCRemoteUI

+ (void)showMessage:(NSString*)message title:(NSString*)title from:(UIViewController*)vc {
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
}

// Asks once for the companion code that PC Remote Setup shows on the PC.
+ (void)withCompanionForAddress:(NSString*)address from:(UIViewController*)vc run:(void (^)(PCRemoteCompanion* companion))block {
    PCRemoteCompanion* companion = [[PCRemoteCompanion alloc] initWithAddress:address];
    if ([companion hasToken]) {
        block(companion);
        return;
    }
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Connect to PC Remote Companion"
                                                                   message:@"Enter the companion code PC Remote Setup showed on the PC (also saved in \"PC Remote details.txt\" on its Desktop). You only need to do this once."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField* field) {
        field.placeholder = @"Code, like K7QM-2XDP-HN4R-WZ8A-T3FB";
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Connect" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action) {
        [companion setToken:alert.textFields.firstObject.text];
        if ([companion hasToken]) {
            block(companion);
        }
    }]];
    [vc presentViewController:alert animated:YES completion:nil];
}

+ (NSString*)describeStatus:(NSDictionary*)status {
    NSMutableArray<NSString*>* lines = [[NSMutableArray alloc] init];
    
    if ([status[@"at_sign_in_screen"] boolValue]) {
        [lines addObject:@"Windows is at the sign-in screen"];
    } else if ([status[@"signed_in_user"] length] > 0) {
        [lines addObject:[NSString stringWithFormat:@"Signed in: %@", status[@"signed_in_user"]]];
    }
    [lines addObject:[status[@"apollo_running"] boolValue] ? @"Apollo: running" : @"Apollo: not running"];
    
    NSDictionary* path = status[@"tailscale_path"];
    if ([path isKindOfClass:[NSDictionary class]] && [path[@"known"] boolValue]) {
        if ([path[@"direct"] boolValue]) {
            [lines addObject:@"Connection: direct"];
        } else {
            NSString* relay = [path[@"relay"] length] > 0 ? [NSString stringWithFormat:@" (via %@)", path[@"relay"]] : @"";
            [lines addObject:[NSString stringWithFormat:@"Connection: relayed%@, expect more lag", relay]];
        }
    }
    
    double memTotal = [status[@"mem_total_mb"] doubleValue] / 1024.0;
    double memUsed = [status[@"mem_used_mb"] doubleValue] / 1024.0;
    [lines addObject:[NSString stringWithFormat:@"CPU %d%% · RAM %.1f of %.0f GB",
                      (int)[status[@"cpu_percent"] doubleValue], memUsed, memTotal]];
    
    for (NSDictionary* gpu in status[@"gpus"]) {
        if (![gpu isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %d°C, %d%% busy",
                          gpu[@"name"], [gpu[@"temp_c"] intValue], [gpu[@"util_percent"] intValue]]];
    }
    
    long uptime = [status[@"uptime_s"] longValue];
    if (uptime > 0) {
        long days = uptime / 86400, hours = (uptime % 86400) / 3600, minutes = (uptime % 3600) / 60;
        NSString* up = days > 0 ? [NSString stringWithFormat:@"%ld d %ld h", days, hours]
                                : [NSString stringWithFormat:@"%ld h %ld min", hours, minutes];
        [lines addObject:[NSString stringWithFormat:@"Up %@", up]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

+ (void)showStatusForAddress:(NSString*)address from:(UIViewController*)vc {
    [self withCompanionForAddress:address from:vc run:^(PCRemoteCompanion* companion) {
        [companion getJSON:@"/api/v1/status" query:nil completion:^(NSDictionary* json, NSString* error) {
            if (error) {
                [self showMessage:error title:@"PC status" from:vc];
                return;
            }
            NSString* title = [json[@"hostname"] length] > 0 ? json[@"hostname"] : @"PC status";
            UIAlertController* alert = [UIAlertController alertControllerWithTitle:title
                                                                           message:[self describeStatus:json]
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"Restart PC…" style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
                [self confirmRestartForAddress:address from:vc];
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
            [vc presentViewController:alert animated:YES completion:nil];
        }];
    }];
}

+ (void)confirmRestartForAddress:(NSString*)address from:(UIViewController*)vc {
    [self withCompanionForAddress:address from:vc run:^(PCRemoteCompanion* companion) {
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Restart the PC?"
                                                                       message:@"Open apps close without saving. Reconnect after about a minute: you'll see the Windows sign-in screen, where you can type your PIN with the keyboard."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Restart" style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
            NSMutableURLRequest* request = [companion requestWithMethod:@"POST" path:@"/api/v1/power" query:nil];
            [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
            request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"action": @"restart", @"delay_s": @5} options:0 error:nil];
            [companion sendRequest:request completion:^(NSDictionary* json, NSString* error) {
                [self showMessage:error ?: @"The PC restarts in 5 seconds. Reconnect in about a minute."
                            title:error ? @"Couldn't restart" : @"Restarting"
                             from:vc];
            }];
        }]];
        [vc presentViewController:alert animated:YES completion:nil];
    }];
}

+ (void)showFilesForAddress:(NSString*)address from:(UIViewController*)vc {
    [self withCompanionForAddress:address from:vc run:^(PCRemoteCompanion* companion) {
        PCRemoteFilesViewController* files = [[PCRemoteFilesViewController alloc] initWithCompanion:companion root:nil path:@""];
        UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:files];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [vc presentViewController:nav animated:YES completion:nil];
    }];
}

+ (void)forgetHelperCodeForAddress:(NSString*)address from:(UIViewController*)vc {
    [[[PCRemoteCompanion alloc] initWithAddress:address] setToken:nil];
    [self showMessage:@"You'll be asked for the code again next time." title:@"Companion code removed" from:vc];
}

#pragma mark Clipboard (Apollo)

+ (NSString*)clipboardError:(NSInteger)status {
    switch (status) {
        case 401:
            return @"Apollo hasn't allowed clipboard for this phone. In Apollo's web page on the PC, open the paired clients list and turn on clipboard for this phone.";
        case 403:
            return @"The clipboard only works while you're streaming.";
        case 404:
            return @"This Apollo version doesn't support clipboard sync.";
        case 0:
            return @"Couldn't reach Apollo on the PC.";
        default:
            return [NSString stringWithFormat:@"Apollo answered with error %ld.", (long)status];
    }
}

+ (void)sendPhoneClipboardToStream:(StreamConfiguration*)config from:(UIViewController*)vc pasteAfter:(BOOL)paste {
    NSString* text = [UIPasteboard generalPasteboard].string;
    if (text.length == 0) {
        [self showMessage:@"Your phone's clipboard has no text to send." title:nil from:vc];
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        HttpManager* hMan = [[HttpManager alloc] initWithAddress:config.host httpsPort:config.httpsPort serverCert:config.serverCert];
        NSInteger status = 0;
        [hMan executeRawRequest:[hMan newClipboardRequestWithText:text] statusCode:&status];
        if (status == 200 && paste) {
            usleep(100 * 1000);
            LiSendKeyboardEvent(0xA2, KEY_ACTION_DOWN, MODIFIER_CTRL);
            LiSendKeyboardEvent(0x56, KEY_ACTION_DOWN, MODIFIER_CTRL);
            usleep(30 * 1000);
            LiSendKeyboardEvent(0x56, KEY_ACTION_UP, MODIFIER_CTRL);
            LiSendKeyboardEvent(0xA2, KEY_ACTION_UP, 0);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (status != 200) {
                [self showMessage:[self clipboardError:status] title:@"Couldn't send the clipboard" from:vc];
            }
        });
    });
}

+ (void)copyPCClipboardFromStream:(StreamConfiguration*)config from:(UIViewController*)vc {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        HttpManager* hMan = [[HttpManager alloc] initWithAddress:config.host httpsPort:config.httpsPort serverCert:config.serverCert];
        NSInteger status = 0;
        NSData* data = [hMan executeRawRequest:[hMan newClipboardRequestWithText:nil] statusCode:&status];
        NSString* text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (status != 200) {
                [self showMessage:[self clipboardError:status] title:@"Couldn't copy the PC clipboard" from:vc];
            } else if (text.length == 0) {
                [self showMessage:@"The PC's clipboard has no text." title:nil from:vc];
            } else {
                [UIPasteboard generalPasteboard].string = text;
                [self showMessage:[NSString stringWithFormat:@"Copied %lu characters to your phone.", (unsigned long)text.length]
                            title:nil from:vc];
            }
        });
    });
}

@end
