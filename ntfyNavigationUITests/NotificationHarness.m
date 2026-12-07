// Private simulator-only fixture. Calls the actual UN delegate, never selection or routing.
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <notify.h>
#import <sqlite3.h>
@interface FixtureResponse : NSObject
@property(nonatomic,strong) UNNotification *notification;
@property(nonatomic,copy) NSString *actionIdentifier;
@end
@implementation FixtureResponse
@end
static void deliver(void) {
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    NSString *topic = NSProcessInfo.processInfo.environment[@"NTFY_NAV_TOPIC"] ?: @"zz-nav-118-regression";
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    // A seeded message's id and server make the tap open that message's page (1.26).
    content.userInfo = @{@"id": env[@"NTFY_NAV_MESSAGE_ID"] ?: NSUUID.UUID.UUIDString, @"time": @"1792515000", @"event": @"message", @"topic": topic, @"message": @"Navigation fixture", @"base_url": env[@"NTFY_NAV_BASE_URL"] ?: @"https://ntfy-me.com"};
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:NSUUID.UUID.UUIDString content:content trigger:nil];
    UNNotification *notification = [NSClassFromString(@"UNNotification") new];
    [notification setValue:request forKey:@"request"];
    FixtureResponse *response = [FixtureResponse new];
    response.notification = notification;
    response.actionIdentifier = UNNotificationDefaultActionIdentifier;
    id<UNUserNotificationCenterDelegate> delegate = UNUserNotificationCenter.currentNotificationCenter.delegate;
    [delegate userNotificationCenter:UNUserNotificationCenter.currentNotificationCenter didReceiveNotificationResponse:(id)response withCompletionHandler:^{ NSLog(@"NAV_FIXTURE_RESPONSE_COMPLETED"); }];
}

static void applyWindowOverrides(UIUserInterfaceStyle style, BOOL forceAX5) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (style != UIUserInterfaceStyleUnspecified) {
                window.overrideUserInterfaceStyle = style;
            }
            if (forceAX5) {
                if (@available(iOS 17.0, *)) {
                    window.traitOverrides.preferredContentSizeCategory = UIContentSizeCategoryAccessibilityExtraExtraExtraLarge;
                }
            }
        }
    }
}

static void seedMinimalSweepIfRequested(void) {
    if (![NSProcessInfo.processInfo.environment[@"NTFY_TEST_SEED_SQLITE"] isEqual:@"1"]) return;
    NSString *groupId = NSBundle.mainBundle.infoDictionary[@"AppGroupId"];
    if (!groupId.length) return;
    NSURL *groupURL = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupId];
    if (!groupURL) return;
    NSString *dbPath = [groupURL URLByAppendingPathComponent:@"ntfy.sqlite"].path;
    if (![NSFileManager.defaultManager fileExistsAtPath:dbPath]) return;

    sqlite3 *db = NULL;
    if (sqlite3_open(dbPath.UTF8String, &db) != SQLITE_OK) { if (db) sqlite3_close(db); return; }
    int subEnt = 5, notifEnt = 1;
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, "SELECT Z_NAME, Z_ENT FROM Z_PRIMARYKEY", -1, &stmt, NULL) == SQLITE_OK) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const char *name = (const char *)sqlite3_column_text(stmt, 0);
            int ent = sqlite3_column_int(stmt, 1);
            if (name && strcmp(name, "Subscription") == 0) subEnt = ent;
            if (name && strcmp(name, "Notification") == 0) notifEnt = ent;
        }
        sqlite3_finalize(stmt);
    }
    sqlite3_exec(db, "DELETE FROM ZNOTIFICATION; DELETE FROM ZSUBSCRIPTION; DELETE FROM ZSEQUENCESTATE;", NULL, NULL, NULL);
    long long now = (long long)[[NSDate date] timeIntervalSince1970];
    double refNow = [[NSDate date] timeIntervalSinceReferenceDate];

    NSString *sql = [NSString stringWithFormat:
        @"INSERT INTO ZSUBSCRIPTION (Z_PK,Z_ENT,Z_OPT,ZENCRYPTED,ZFCMSUBSCRIBED,ZLASTEVENTTIME,ZPINNED,ZSEQUENCERECONCILE,ZBASEURL,ZTOPIC) "
         "VALUES (1,%d,1,0,1,0,0,0,'http://127.0.0.1:1','deploys');"
         "INSERT INTO ZSUBSCRIPTION (Z_PK,Z_ENT,Z_OPT,ZENCRYPTED,ZFCMSUBSCRIBED,ZLASTEVENTTIME,ZPINNED,ZSEQUENCERECONCILE,ZBASEURL,ZTOPIC) "
         "VALUES (2,%d,1,1,1,0,0,0,'http://127.0.0.1:1','e2e-vault');"
         "INSERT INTO ZNOTIFICATION (Z_PK,Z_ENT,Z_OPT,ZPRESENTED,ZREAD,ZPRIORITY,ZTIME,ZSTOREDAT,ZSUBSCRIPTION,ZID,ZSEQUENCEID,ZSEQUENCEKEY,ZTITLE,ZMESSAGE,ZACTIONS,ZTAGS,ZENCRYPTION,ZALERTED) "
         "VALUES (1,%d,1,1,0,5,%lld,%f,1,'q-probe-0','q-probe-0','http://127.0.0.1:1/deploys/q-probe-0','Probe question 0?','Probe body 0: a tap on this text opens the page and never answers the agent.','[{\"id\":\"approve-0\",\"action\":\"http\",\"label\":\"Approve\",\"url\":\"http://127.0.0.1:8765/ok\",\"method\":\"POST\",\"body\":\"reply:p0:approve\"},{\"id\":\"reject-0\",\"action\":\"http\",\"label\":\"Reject\",\"url\":\"http://127.0.0.1:8765/ok\",\"method\":\"POST\",\"body\":\"reply:p0:reject\"}]','agent',0,1);"
         "INSERT INTO ZNOTIFICATION (Z_PK,Z_ENT,Z_OPT,ZPRESENTED,ZREAD,ZPRIORITY,ZTIME,ZSTOREDAT,ZSUBSCRIPTION,ZID,ZSEQUENCEID,ZSEQUENCEKEY,ZTITLE,ZMESSAGE,ZACTIONS,ZTAGS,ZENCRYPTION,ZALERTED) "
         "VALUES (2,%d,1,1,0,5,%lld,%f,1,'q-probe-1','q-probe-1','http://127.0.0.1:1/deploys/q-probe-1','Probe question 1?','Probe body 1: a tap on this text opens the page and never answers the agent.','[{\"id\":\"approve-1\",\"action\":\"http\",\"label\":\"Approve\",\"url\":\"http://127.0.0.1:8765/ok\",\"method\":\"POST\",\"body\":\"reply:p1:approve\"},{\"id\":\"reject-1\",\"action\":\"http\",\"label\":\"Reject\",\"url\":\"http://127.0.0.1:8765/ok\",\"method\":\"POST\",\"body\":\"reply:p1:reject\"}]','agent',0,1);"
         "UPDATE Z_PRIMARYKEY SET Z_MAX=2 WHERE Z_NAME='Subscription';"
         "UPDATE Z_PRIMARYKEY SET Z_MAX=2 WHERE Z_NAME='Notification';",
        subEnt, subEnt,
        notifEnt, now - 60, refNow - 60.0,
        notifEnt, now - 120, refNow - 120.0];
    sqlite3_exec(db, sql.UTF8String, NULL, NULL, NULL);
    sqlite3_close(db);
    NSLog(@"NAV_HARNESS_SEEDED_SQLITE");
}

__attribute__((constructor)) static void setup(void) {
    seedMinimalSweepIfRequested();
    int token;
    notify_register_dispatch("ntfy.navigation.fixture.response", &token, dispatch_get_main_queue(), ^(int t){ deliver(); });
    NSString *styleEnv = NSProcessInfo.processInfo.environment[@"NTFY_TEST_INTERFACE_STYLE"];
    UIUserInterfaceStyle forcedStyle = UIUserInterfaceStyleUnspecified;
    if ([styleEnv isEqualToString:@"dark"]) forcedStyle = UIUserInterfaceStyleDark;
    else if ([styleEnv isEqualToString:@"light"]) forcedStyle = UIUserInterfaceStyleLight;
    BOOL forceAX5 = [NSProcessInfo.processInfo.environment[@"NTFY_TEST_CONTENT_SIZE"] isEqualToString:@"ax5"];
    if (forcedStyle != UIUserInterfaceStyleUnspecified || forceAX5) {
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){
            applyWindowOverrides(forcedStyle, forceAX5);
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){
            applyWindowOverrides(forcedStyle, forceAX5);
        }];
    }
    if ([NSProcessInfo.processInfo.environment[@"NTFY_NAV_COLD_RESPONSE"] isEqual:@"1"]) {
        __block id observer;
        observer = [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){
            [NSNotificationCenter.defaultCenter removeObserver:observer];
            dispatch_async(dispatch_get_main_queue(), ^{ deliver(); });
        }];
    }
}
