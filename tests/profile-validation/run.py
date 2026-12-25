"""Exercise packaging preflight with synthetic profiles; no signing or deployment."""
import copy
import datetime
import pathlib
import plistlib
import subprocess
import sys
import tempfile

project = pathlib.Path(__file__).resolve().parents[2]
script = (project / 'extensions/package-audit.sh').read_text()
preflight = script.split('<<\'PY\'\n', 1)[1].split('\nPY\n', 1)[0]
team = 'ABCDE12345'


def profile(identifier, host=False, audit=False):
    ent = {'com.apple.developer.team-identifier': team, 'com.apple.application-identifier': team + '.' + identifier}
    if host:
        ent['com.apple.developer.system-extension.install'] = True
    if audit:
        ent['com.apple.developer.endpoint-security.client'] = True
    return {'TeamIdentifier': [team], 'ExpirationDate': datetime.datetime.now() + datetime.timedelta(days=1), 'Entitlements': ent}


def check(name, host, extension, succeeds=False):
    with tempfile.TemporaryDirectory(prefix='ailock-profile-fixture-') as temporary:
        root = pathlib.Path(temporary)
        for label, value in [('host', host), ('audit', extension)]:
            (root / (label + '.plist')).write_bytes(plistlib.dumps(value))
        result = subprocess.run([sys.executable, '-c', preflight, str(root)], capture_output=True, text=True)
        assert (result.returncode == 0) == succeeds, name + ': ' + result.stderr
        if succeeds:
            assert plistlib.loads((root / 'host.entitlements').read_bytes())['com.apple.developer.system-extension.install'] is True
            assert plistlib.loads((root / 'audit.entitlements').read_bytes())['com.apple.developer.endpoint-security.client'] is True
        print('PASS:', name)


host = profile('com.laogu.ailock', host=True)
audit = profile('com.laogu.ailock.auditprototype', audit=True)
check('matching host and audit profiles are accepted', host, audit, succeeds=True)
missing = copy.deepcopy(audit)
missing['Entitlements'].pop('com.apple.developer.endpoint-security.client')
check('unapproved ES profile is rejected', host, missing)
missing = copy.deepcopy(host)
missing['Entitlements'].pop('com.apple.developer.system-extension.install')
check('host profile without system extension installation is rejected', missing, audit)
expired = copy.deepcopy(host)
expired['ExpirationDate'] = datetime.datetime.now() - datetime.timedelta(days=1)
check('expired profile is rejected', expired, audit)
wrong = copy.deepcopy(audit)
wrong['Entitlements']['com.apple.application-identifier'] = team + '.com.other.extension'
check('a profile for another extension is rejected', host, wrong)
other = copy.deepcopy(audit)
other['TeamIdentifier'] = ['ZZZZZ99999']
other['Entitlements']['com.apple.developer.team-identifier'] = 'ZZZZZ99999'
other['Entitlements']['com.apple.application-identifier'] = 'ZZZZZ99999.com.laogu.ailock.auditprototype'
check('profiles from different teams are rejected', host, other)
