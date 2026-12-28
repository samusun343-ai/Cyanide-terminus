//
//  SmartIOTriggerViewController.m
//  Cyanide
//
//  Dedicated SmartIO page (Settings -> Lara -> SmartIO Trigger):
//  fire the read-only IORegistry probe or the standalone phase-2
//  trigger on demand, any number of times, with no exploit run and
//  no settings apply required. Selector 0 (_extForcePanic) is never
//  called by smartio_trigger_standalone. All output lands in
//  live.log ([SMARTIO-PROBE] / [SMARTIO-TRIG]) via the LogTextView
//  printf mirror.
//

#import "SmartIOTriggerViewController.h"
#import "../LogTextView.h"
#import "smartio_research.h"
#import "smartio_trigger.h"

@interface SmartIOTriggerViewController ()
{
    BOOL _running;
    NSInteger _runs;
    NSString *_lastStatus;
}
@end

@implementation SmartIOTriggerViewController

- (instancetype)init
{
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) {
        _lastStatus = @"Idle. Results are written to live.log ([SMARTIO-PROBE] / [SMARTIO-TRIG] / [DEKKER]).";
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"SmartIO Trigger";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return 12;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"smartio"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"smartio"];
    }
    if (indexPath.row == 0) {
        cell.textLabel.text = _running ? @"Probe running…" : @"Run probe (read-only)";
        cell.detailTextLabel.text = @"IORegistry matching + property dump";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 1) {
        cell.textLabel.text = _running ? @"Trigger running…" : @"Fire trigger";
        cell.detailTextLabel.text = @"AppleSmartIO selectors 3/1/2 (0 = _extForcePanic, never called)";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 2) {
        cell.textLabel.text = _running ? @"Dekker stress running…" : @"Dekker/UAT churn stress";
        cell.detailTextLabel.text = @"Concurrent IOSurface create/destroy (DART/UAT pressure)";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 3) {
        cell.textLabel.text = _running ? @"CG PDF probe running…" : @"CG PDF Type5 probe";
        cell.detailTextLabel.text = @"Crash oracle on 27.0.x (may crash this app); control R=1 first";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 4) {
        cell.textLabel.text = _running ? @"Wasm probe running…" : @"Wasm/JSC probe";
        cell.detailTextLabel.text = @"WebAssembly baseline in this process (module f()=42)";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 5) {
        cell.textLabel.text = _running ? @"Persist probe running…" : @"Persist surface probe";
        cell.detailTextLabel.text = @"Writable-location map (sentinel write+unlink) + LaunchDaemons list";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 6) {
        cell.textLabel.text = _running ? @"Runner probe running…" : @"Runner trigger-store probe";
        cell.detailTextLabel.text = @"E5 census: Shortcuts/MDM/persona-prefs stores (read-only + sentinel)";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 7) {
        cell.textLabel.text = _running ? @"Syshost probe running…" : @"Syshost census probe";
        cell.detailTextLabel.text = @"Signed-host process list + IconState/WebClips/installd stores (read-only + sentinel)";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 8) {
        cell.textLabel.text = _running ? @"Chain build running…" : @"Chain builder (full sequence)";
        cell.detailTextLabel.text = @"S0 VoIP eligibility -> S3 Wasm hosting -> S4 stores census (clean model sequence)";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 9) {
        cell.textLabel.text = _running ? @"SB tweak probe running…" : @"SB tweak target probe";
        cell.detailTextLabel.text = @"SpringBoard pid locate -> Wasm ready -> fault-guard ready (RemoteCall not fired)";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else if (indexPath.row == 10) {
        cell.textLabel.text = _running ? @"Gravity Lite running…" : @"Gravity Lite (Wasm) probe";
        cell.detailTextLabel.text = @"WebAssembly Gravity Lite core: instantiate + 360 ticks; session-gated SB apply after GL-OK";
        cell.accessoryType = _running ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = _running ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    } else {
        cell.textLabel.text = _lastStatus;
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)runAction:(NSInteger)action
{
    if (_running) return;
    _running = YES;
    _lastStatus = action == 0 ? @"Probe running…" : action == 1 ? @"Trigger running…" : action == 2 ? @"Dekker stress running…" : action == 3 ? @"CG PDF probe running…" : action == 4 ? @"Wasm probe running…" : action == 6 ? @"Runner probe running…" : action == 7 ? @"Syshost probe running…" : action == 8 ? @"Chain build running…" : action == 9 ? @"SB tweak probe running…" : action == 10 ? @"Gravity Lite running…" : @"Persist probe running…";
    [self.tableView reloadData];
    printf("[SMARTIO-PAGE] manual %s fired from SmartIO page\n", action == 0 ? "probe" : action == 1 ? "trigger" : action == 2 ? "dekker" : action == 3 ? "cgpdf" : action == 4 ? "wasm" : action == 6 ? "runner" : action == 7 ? "syshost" : action == 8 ? "chain" : action == 9 ? "sbtweak" : action == 10 ? "gravity" : "persist");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int result = action == 0 ? research_smartio() : action == 1 ? smartio_trigger_standalone() : action == 2 ? dekker_stress_run() : action == 3 ? cgpdf_shading_probe_run() : action == 4 ? wasm_probe_run() : action == 6 ? runner_probe_run() : action == 7 ? syshost_probe_run() : action == 8 ? chain_build_run() : action == 9 ? sbtweak_probe_run() : action == 10 ? gravitylite_run() : persist_probe_run();
        dispatch_async(dispatch_get_main_queue(), ^{
            _running = NO;
            _runs++;
            _lastStatus = [NSString stringWithFormat:@"%@ done (run %ld, result=%d). See live.log for [%@] lines.",
                                                   action == 0 ? @"Probe" : action == 1 ? @"Trigger" : action == 2 ? @"Dekker" : action == 3 ? @"CGPDF" : action == 4 ? @"WASM" : action == 6 ? @"RUNNER" : action == 7 ? @"SYSHOST" : action == 8 ? @"CHAIN" : action == 9 ? @"SBTWEAK" : action == 10 ? @"GRAVITY" : @"PERSIST",
                                                   (long)_runs, result,
                                                   action == 0 ? @"SMARTIO-PROBE" : action == 1 ? @"SMARTIO-TRIG" : action == 2 ? @"DEKKER" : @"SMARTIO-TRIG"];
            printf("[SMARTIO-PAGE] manual %s done result=%d (run %ld)\n",
                   action == 0 ? "probe" : action == 1 ? "trigger" : action == 2 ? "dekker" : action == 3 ? "cgpdf" : action == 4 ? "wasm" : action == 6 ? "runner" : action == 7 ? "syshost" : action == 8 ? "chain" : action == 9 ? "sbtweak" : action == 10 ? "gravity" : "persist", result, (long)_runs);
            [self.tableView reloadData];
        });
    });
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row == 0) [self runAction:0];
    else if (indexPath.row == 1) [self runAction:1];
    else if (indexPath.row == 2) [self runAction:2];
    else if (indexPath.row == 3) [self runAction:3];
    else if (indexPath.row == 4) [self runAction:4];
    else if (indexPath.row == 5) [self runAction:5];
    else if (indexPath.row == 6) [self runAction:6];
    else if (indexPath.row == 7) [self runAction:7];
    else if (indexPath.row == 8) [self runAction:8];
    else if (indexPath.row == 9) [self runAction:9];
    else if (indexPath.row == 10) [self runAction:10];
}

@end
