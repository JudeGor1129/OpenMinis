#!/usr/bin/env python3
"""Source and mutation guards only, NOT Swift compilation or XCTest."""
import copy,json,re
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
FILES={'model':'src/ios/Providers/WorkBuddy/WorkBuddyCredits.swift',
       'ui':'src/ios/Views/Providers/WorkBuddyCreditsSection.swift',
       'store':'src/ios/Providers/WorkBuddy/WorkBuddyCreditStore.swift',
       'tests':'src/ios/MinisTests/WorkBuddyTests.swift',
       'runner':'scripts/ios15/check-workbuddy-swift.py'}
OLD=['RoutesStayAtTheFirstPartyOrigin','HandoffAndChatRejectUntrustedURLs','PollOnlyContinuesOnExplicitPending',
     'RefreshUsesAbsoluteMillisecondsAndRelativeSeconds','AccountRefreshMustConfirmTheSamePersonalAccount',
     'CreditsRemainDecimalAndUnknownPlanIsNotInvented','CheckInUsesServerFlagsRatherThanRewardAssumptions',
     'QuotaDescriptorRecognizesWorkBuddyWithoutRelayProbes','CatalogIsAccountScopedAndPreservesServerCapabilities']
NEW=['StateMatrix','ExplainsUnknownInactiveAndFailure','DoesNotInferEligibilityFromReward',
     'CreditErrorsDoNotInventCheckInFailure','RequiresSeparateRefreshAfterInvalidation','ShowsOnlyReportedReward','PreservesInactiveParserContract']
def compact(s):return re.sub(r'\s+','','\n'.join(x for x in s.splitlines() if not x.lstrip().startswith('//')))
def between(s,a,b):return s.partition(a)[2].partition(b)[0]
def errors(f,catalog):
    result=[]
    def need(ok,msg):
        if not ok: result.append(msg)
    presenter=between(f['model'],'struct WorkBuddyCheckInPresentation {','enum WorkBuddyNumber {')
    model,ui,tests=map(compact,[presenter,f['ui'],f['tests']])
    clauses=['if isBusy { state = .querying }','else if status?.checkedIn == true { state = .checkedIn }',
      'else if let status = status, !status.active { state = .inactive }',
      'else if error == WorkBuddyDataError.checkInFailed.localizedDescription { state = .failed }',
      'else if status == nil { state = error == nil ? .unknown : .failed }',
      'else if !isEnabled { state = .providerDisabled }','else { state = .available }']
    pos=[model.find(compact(x)) for x in clauses]
    need(all(n>=0 for n in pos) and pos==sorted(pos),'state precedence and shared error separation')
    need('varcanClaim:Bool{state==.available}' in model,'positive-only claim eligibility')
    need('varcanRefresh:Bool{state!=.querying}' in model,'independent refresh gate')
    need(presenter and not any(x in model for x in ['Task{','URLSession','WorkBuddyAPI.','UserDefaults','WorkBuddyCreditStore']),'pure presenter')
    need('guardactiveelse{return.init(active:false,checkedIn:false,credit:nil)}' in compact(f['model']),'unchanged inactive parser')
    need('WorkBuddyCheckInPresentation(status:state?.checkIn,isBusy:busy,isEnabled:instance.isEnabled,error:state?.error)' in ui,'actual snapshot presenter wiring')
    need('guardcheckIn.canClaimelse{return}' in ui and '.disabled(!checkIn.canClaim)' in ui,'disabled button and action guard')
    need('Text(verbatim:checkIn.buttonTitle)' in ui and 'ifcheckIn.state==.querying{ProgressView()}' in ui,'busy label plus progress')
    header=between(ui,'}header:{','}footer:{')
    need('awaitstore.refresh(instanceId:instance.id)' in header and '.disabled(!checkIn.canRefresh)' in header
         and 'store.checkIn(' not in header and 'ifbusy' not in header,'read-only recovery button always visible')
    need('Text(verbatim:checkIn.message)' in ui and '.accessibilityHint(Text(verbatim:checkIn.message))' in ui,'visible and accessible state reason')
    need('if!busy,letmessage=state?.error' in ui,'stale error suppressed while busy')
    need('.onDisappear{store.cancelClaims(instanceId:instance.id)}' in ui
         and 'get:{store.automaticEnabled(instanceId:instance.id)}' in ui
         and 'set:{store.setAutomatic($0,instanceId:instance.id)}' in ui,'existing cancel and opt-in wiring')
    need('current.active && !current.checkedIn' in f['store']
         and 'UserDefaults.standard.string(forKey: key(instanceId)) == digest(binding.uid)' in f['store'],'server eligibility and default-off unchanged')
    need(all('functest'+name+'(' in tests for name in OLD+['CheckInPresenter'+n for n in NEW]),'all 9 old and 7 new XCTest methods retained')
    need('forenabledin[false,true]' in tests and 'forbusyin[false,true]' in tests
         and 'XCTAssertEqual(value.state,expected)' in tests and 'XCTAssertEqual(value.canClaim,expected==.available)' in tests
         and 'XCTAssertEqual(value.canRefresh,!busy)' in tests and tests.count('WorkBuddyCheckInPresentation(')>=8,'production XCTest state/action matrix')
    need("'WorkBuddyCredits'" in f['runner'] and "run(['xcrun','swift','test'" in f['runner']
         and 'check-workbuddy-checkin-ui.py' in f['runner'] and '{len(methods)}' in f['runner'],'real production Swift runner')
    need('No claim request was sent' not in presenter and 'No claim will be sent while it is inactive' in presenter,'no unobserved request history claims')
    keys=set(re.findall(r'AppLocalized\("([^"\n]+)"\)',presenter))|{'Refresh credits and check-in status'}
    old={'Daily check-in','Checked in today','Checked in today (+%@ credits)','Not checked in today'}
    need(len(keys-old)==11,'11 new strings found')
    for key in keys:
        loc=catalog.get(key,{}).get('localizations',{}); zh=loc.get('zh-Hans',{}).get('stringUnit',{})
        need(zh.get('state')=='translated' and bool(zh.get('value')),'Chinese '+key)
        if key not in old:
            en=loc.get('en',{}).get('stringUnit',{})
            need(en.get('state')=='translated' and en.get('value')==key,'English '+key)
    return result

def main():
    files={k:(ROOT/v).read_text() for k,v in FILES.items()}
    catalog=json.loads((ROOT/'src/ios/Localizable.xcstrings').read_text())['strings']
    assert not errors(files,catalog),errors(files,catalog)
    mutations=[('model','state == .available','state != .querying'),('model','state != .querying','canClaim'),
      ('model','if isBusy { state = .querying }','if false { state = .querying }'),
      ('model','else if status == nil { state = error == nil ? .unknown : .failed }','else if status == nil { state = .inactive }'),
      ('ui','.disabled(!checkIn.canClaim)','.disabled(false)'),('ui','guard checkIn.canClaim else { return }',''),
      ('ui','.disabled(!checkIn.canRefresh)','.disabled(!checkIn.canClaim)'),
      ('ui','await store.refresh(instanceId: instance.id)','await store.checkIn(instanceId: instance.id)'),
      ('store','current.active && !current.checkedIn','current.active'),
      ('ui','.onDisappear { store.cancelClaims(instanceId: instance.id) }',''),
      ('tests','func testRoutesStayAtTheFirstPartyOrigin(','func removed('),
      ('model','No claim will be sent while it is inactive','No claim request was sent')]
    for key,old,new in mutations:
        assert old in files[key],old
        bad=files.copy();bad[key]=bad[key].replace(old,new,1)
        assert errors(bad,catalog),'missed mutation '+old
    bad=copy.deepcopy(catalog);bad['Check-in unavailable']['localizations'].pop('zh-Hans')
    assert errors(files,bad),'missing translation not detected'
    methods = len(re.findall(r'^\s+func (test\w+)\(', files['tests'], re.M))
    print(f'PASS: production UI source contracts, 13 negative guards, {methods} XCTest declarations and bilingual strings')
    print('NOT RUN: Swift compilation, XCTest execution, live sign-in or check-in.')
if __name__=='__main__':main()
