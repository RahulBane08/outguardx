"""Test-only helper: reads the test id list (ids only). Not imported by eval_r2."""
import os, json
def test_ids():
    p = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'train', 'data_r2', 'test_manifest.json')
    m = json.load(open(p))
    return m['splits']['test']['career_ids'] if 'splits' in m else m['career_ids']
