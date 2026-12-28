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
        _lastStatus = @"Idle. Results are written to live.log ([SMARTIO-PROBE] / [SMARTIO-TRIG]).";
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
    return 3;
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
    } else {
        cell.textLabel.text = _lastStatus;
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)runProbe:(BOOL)probe
{
    if (_running) return;
    _running = YES;
    _lastStatus = probe ? @"Probe running…" : @"Trigger running…";
    [self.tableView reloadData];
    printf("[SMARTIO-PAGE] manual %s fired from SmartIO page\n", probe ? "probe" : "trigger");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int result = probe ? research_smartio() : smartio_trigger_standalone();
        dispatch_async(dispatch_get_main_queue(), ^{
            _running = NO;
            _runs++;
            _lastStatus = [NSString stringWithFormat:@"%@ done (run %ld, result=%d). See live.log for [SMARTIO-%@] lines.",
                                                   probe ? @"Probe" : @"Trigger",
                                                   (long)_runs, result,
                                                   probe ? @"PROBE" : @"TRIG"];
            printf("[SMARTIO-PAGE] manual %s done result=%d (run %ld)\n",
                   probe ? "probe" : "trigger", result, (long)_runs);
            [self.tableView reloadData];
        });
    });
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row == 0) [self runProbe:YES];
    else if (indexPath.row == 1) [self runProbe:NO];
}

@end
