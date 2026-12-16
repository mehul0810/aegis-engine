import os
import json
import shutil
import subprocess
from pathlib import Path
import tempfile
import unittest

from cook_landscape import compile_brief, cook, PRESETS


class LandscapeTests(unittest.TestCase):
    def setUp(self):
        self.zone = dict(center=[0, 0], radii=[20, 30], profile="alpine")
        self.doc = dict(version=1, cloud=.6, snowLine=800, zones=[self.zone])

    def test_all_presets_and_custom(self):
        self.doc["zones"] = [dict(self.zone, profile=x) for x in [*PRESETS, [0, 1, 0, .5]]]
        text = compile_brief(json.dumps(self.doc))
        self.assertEqual(text, compile_brief(json.dumps(self.doc, indent=2, sort_keys=True)))
        self.assertNotIn("@", text)
        table = text.split("constant Zone zones[] = {", 1)[1].split("};", 1)[0]
        self.assertEqual(table.count("{float4("), len(self.doc["zones"]))

    @unittest.skipUnless(shutil.which("xcrun"), "Requires Apple's Metal toolchain")
    def test_cooked_library_supports_both_terrain_interfaces(self):
        with tempfile.TemporaryDirectory() as root:
            source = Path(root) / "consumer.metal"
            source.write_text(compile_brief(json.dumps(self.doc)) + """
                using namespace metal;
                kernel void landscape_probe(device float4 *out [[buffer(0)]],
                                             texture2d<float> occlusion [[texture(0)]],
                                             uint id [[thread_position_in_grid]]) {
                    float3 p=float3(float(id),1,0), up=float3(0,1,0);
                    p=aegis_land::project_forward(float4x4(1.),float4(p,1.)).xyz;
                    float4 zone=aegis_land::field(p.xz);
                    float3 legacy=aegis_land::terrain(float3(.3),p,1.,.2,zone);
                    float4 m=aegis_land::terrain_surface(float4(legacy,.7),p,up,
                                                         float3(.2,0,.2),zone,0.,.1);
                    float2 wave=aegis_land::wind_chop(p.xz,1.,.2);
                    float2 cloud=aegis_land::deck(p,up,1.,.4);
                    float4 transform=float4(.5,.5,.001,.001);
                    float2 height=float2(-5,100);
                    float4 fill=aegis_land::roof_irradiance(occlusion,p,up,transform,height,8.);
                    float shade=aegis_land::roof_visibility(occlusion,p,up,transform,height,4.);
                    float stripe=aegis_land::stripe_coverage(.4,.23,.07);
                    m=aegis_land::weathered_render(m,float4(.5),p.xy,.02,.8,.53);
                    auto finish=aegis_land::sample_relief(occlusion,occlusion,p.xz,
                                                          float2(.02,0),float2(0,.02));
                    float3 normal=aegis_land::relief_normal(up,float3(1,0,0),float3(0,0,1),
                                                            finish.slope,finish.cavity);
                    m+=float4(normal*finish.pigment,finish.roughness);
                    auto soil=aegis_land::contour_ground(m,p,up,float3(.02),zone,0.,.45,false,3.4);
                    float3 crest=aegis_land::surf_detail(p.xz,.1,1.,.5,.02,.03,.5,.6);
                    float2 column=aegis_land::cloud_column(cloud,p.xz,up.xz,.7);
                    float3 air=aegis_land::aerial(legacy,legacy,.3,.5,.6);
                    float3 leaves=aegis_land::leaf_cluster(m.rgb,soil.normal,up,p,.1,.5);
                    float3 light=aegis_land::street_irradiance(air,leaves,fill,fill,column.x,up.y);
                    m=aegis_land::patched_surface(soil.surface,p.xz,.1,.45,.6);
                    m.rgb=aegis_land::film_return(m.rgb,crest+light,.1,.45,m.a,.1);
                    out[id]=m+float4(wave,cloud)+fill*(shade+stripe+aegis_land::roof_transition(p));
                }
            """, encoding="utf8")
            subprocess.run(["xcrun", "--sdk", "macosx", "metal", "-c", str(source),
                            "-o", str(source.with_suffix(".air"))], check=True)

    def test_invalid(self):
        for delta in [dict(version=True), dict(cloud=float("nan")), dict(zones=[]),
                      dict(zones=[self.zone]*17), dict(snowLine=1e10), dict(extra=1), dict(daylight=None),
                      dict(daylight=dict(pivot=.18, contrast=3, offsetEV=0))]:
            with self.assertRaises(ValueError):
                compile_brief(json.dumps({**self.doc, **delta}))
        for delta in [dict(profile="invalid"), dict(profile=[1, 2, 0, 0]), dict(radii=[0, 2]),
                      dict(center=[1]), dict(center=[False, 1]), dict(center=["0);", 7])]:
            with self.assertRaises(ValueError):
                compile_brief(json.dumps(dict(self.doc, zones=[{**self.zone, **delta}])))
        for raw in [b" "*16385, b'{"cloud":0,"cloud":1}']:
            with self.assertRaises(ValueError):
                compile_brief(raw)

    def test_recovery(self):
        with tempfile.TemporaryDirectory() as root:
            src, dst = Path(root)/"source", Path(root)/"result"
            src.write_text(json.dumps(self.doc))
            cook(src, dst)
            prior = dst.read_bytes()
            alias = Path(root)/"alias"
            os.link(dst, alias)
            for pairs in [[(alias, src)], [(dst, src)], [(src, dst)], [(src, src)]*17]:
                with self.assertRaises(ValueError):
                    cook(src, dst, pairs)
                self.assertEqual(dst.read_bytes(), prior)
            src.write_text("{")
            with self.assertRaises(ValueError):
                cook(src, dst)
            self.assertEqual(dst.read_bytes(), prior)
            src.write_text(json.dumps(dict(self.doc, cloud=.2)))
            cook(src, dst)
            self.assertNotEqual(dst.read_bytes(), prior)


if __name__ == "__main__":
    unittest.main()
