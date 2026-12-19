import sys, unittest
sys.path.insert(0, __file__.rsplit('/',1)[0])
import main as m
class T(unittest.TestCase):
    def test_flip(self):
        self.assertEqual(m.flip_bbox(0.1,0.2,0.4,0.6),(0.6,0.4,0.9,0.8))
    def test_bearing_center(self):
        b,rel=m.bearing_from_box(0.4,0.6); self.assertAlmostEqual(rel,0)
    def test_bearing_heading(self):
        b,rel=m.bearing_from_box(0.4,0.6,heading=90); self.assertAlmostEqual(b,90)
    def test_depth_window(self):
        self.assertIsNone(m.median_valid_depth([100]*10))
        self.assertIsNone(m.median_valid_depth([20000]*10))
        self.assertEqual(m.median_valid_depth([3000]*10),3000)
        self.assertIsNone(m.median_valid_depth([3000]*3))
    def test_datagrams_no_range(self):
        d={'label':'car','confidence':0.9,'range_m':None,'bearing_deg':10}
        obs=[x['obs'] for x in m.datagrams(d,1.0)]
        self.assertEqual(obs,['MOTION','BEARING'])
    def test_datagrams_range(self):
        d={'label':'person','confidence':0.9,'range_m':3.0,'bearing_deg':10}
        obs=[x['obs'] for x in m.datagrams(d,1.0)]
        self.assertEqual(obs,['MOTION','RANGE','BEARING'])
if __name__=='__main__': unittest.main()
