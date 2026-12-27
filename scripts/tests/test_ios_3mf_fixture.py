"""Check the 3MF inputs generated for the mobile ABI integration tests."""
from collections import Counter
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
import zipfile


SCRIPT = Path(__file__).resolve().parents[1] / 'make_ios_3mf_fixture.py'
NS = {'m': 'http://schemas.microsoft.com/3dmanufacturing/core/2015/02'}
MESH_SUBDIVISIONS = 4


class Ios3mfFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temporary.cleanup)
        cls.directory = Path(temporary.name)
        subprocess.run([sys.executable, '-B', str(SCRIPT), str(cls.directory / 'orca-project.3mf'),
                        '--padding-mib', '1', '--mesh-subdivisions', str(MESH_SUBDIVISIONS)], check=True)

    def test_legacy_archives_share_geometry_and_settings_with_distinct_generators(self):
        applications = {
            'orca-snapshot-project.3mf': 'OrcaSlicer-02.08.01.55',
            'prusa-project.3mf': 'PrusaSlicer-2.9.0',
            'slic3r-no-application.3mf': None,
        }
        for filename, application in applications.items():
            with self.subTest(filename=filename), zipfile.ZipFile(self.directory / filename) as archive:
                model = ET.fromstring(archive.read('3D/3dmodel.model'))
                metadata = {element.get('name'): element.text for element in model.findall('m:metadata', NS)}
                self.assertEqual(metadata.get('Application'), application)
                self.assertEqual('Application' in metadata, application is not None)
                self.assertEqual(metadata.get('slic3rpe:Version3mf'), '1')

                objects = model.findall('m:resources/m:object', NS)
                self.assertEqual(len(objects), 1)
                self.assertEqual(len(objects[0].findall('m:mesh/m:vertices/m:vertex', NS)), 8)
                self.assertEqual(len(objects[0].findall('m:mesh/m:triangles/m:triangle', NS)), 12)
                placements = model.findall('m:build/m:item', NS)
                self.assertEqual([item.get('objectid') for item in placements], [objects[0].get('id')] * 2)
                self.assertEqual([item.get('transform').split() for item in placements], [
                    '1 0 0 0 1 0 0 0 1 0 0 0'.split(), '1 0 0 0 1 0 0 0 1 30 0 0'.split(),
                ])

                settings = archive.read('Metadata/Slic3r_PE.config').decode().splitlines()
                self.assertTrue(settings[0].startswith('; '))
                self.assertEqual(settings[1:], ['', '; layer_height = 0.09', '; wall_loops = 9'])
                model_config = ET.fromstring(archive.read('Metadata/Slic3r_PE_model.config'))
                object_config = model_config.find('object')
                self.assertEqual(object_config.get('id'), objects[0].get('id'))
                self.assertEqual(object_config.find('metadata[@type="object"][@key="wall_loops"]').get('value'), '5')
                self.assertEqual(object_config.find('volume').attrib, {'firstid': '0', 'lastid': '11'})

    def test_bambu_format_fixture_keeps_its_settings_and_stored_padding(self):
        with zipfile.ZipFile(self.directory / 'orca-project.3mf') as archive:
            model = ET.fromstring(archive.read('3D/3dmodel.model'))
            self.assertEqual(model.findtext('m:metadata[@name="Application"]', namespaces=NS), 'OrcaSlicer-2.5.1')
            self.assertEqual(len(model.findall('m:build/m:item', NS)), 1)
            self.assertEqual(json.loads(archive.read('Metadata/project_settings.config')), {'layer_height': '0.16'})
            self.assertNotIn('Metadata/Slic3r_PE_model.config', archive.namelist())
            padding = archive.getinfo('Metadata/import-regression.bin')
            self.assertEqual(padding.compress_type, zipfile.ZIP_STORED)
            self.assertEqual(padding.file_size, 1024 * 1024)

    def test_dense_mesh_has_closed_outward_wound_geometry(self):
        with zipfile.ZipFile(self.directory / 'dense-mesh.3mf') as archive:
            self.assertEqual(set(archive.namelist()), {'[Content_Types].xml', '_rels/.rels', '3D/3dmodel.model'})
            self.assertEqual(archive.getinfo('3D/3dmodel.model').compress_type, zipfile.ZIP_DEFLATED)
            with archive.open('3D/3dmodel.model') as stream:
                model = ET.parse(stream).getroot()
        self.assertEqual(model.get('unit'), 'millimeter')
        obj, = model.findall('m:resources/m:object', NS)
        placement, = model.findall('m:build/m:item', NS)
        self.assertEqual(placement.get('objectid'), obj.get('id'))
        vertices = [tuple(float(vertex.get(axis)) for axis in 'xyz')
                    for vertex in obj.findall('m:mesh/m:vertices/m:vertex', NS)]
        triangles = [tuple(int(face.get(axis)) for axis in ('v1', 'v2', 'v3'))
                     for face in obj.findall('m:mesh/m:triangles/m:triangle', NS)]
        self.assertEqual(len(vertices), 2 * (MESH_SUBDIVISIONS + 1)**2)
        self.assertEqual(len(triangles), 4 * MESH_SUBDIVISIONS**2 + 8 * MESH_SUBDIVISIONS)
        self.assertEqual(len(set(vertices)), len(vertices))
        self.assertEqual({index for triangle in triangles for index in triangle}, set(range(len(vertices))))
        for axis in zip(*vertices):
            self.assertEqual((min(axis), max(axis)), (0, 20))

        edges = Counter()
        signed_volume = 0
        for a, b, c in triangles:
            edges.update(((a, b), (b, c), (c, a)))
            origin, end_b, end_c = vertices[a], vertices[b], vertices[c]
            u = [b_coord - a_coord for a_coord, b_coord in zip(origin, end_b)]
            v = [c_coord - a_coord for a_coord, c_coord in zip(origin, end_c)]
            normal = (u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0])
            self.assertTrue(any(normal))
            signed_volume += sum(position * component for position, component in zip(origin, normal)) / 6
        for (a, b), count in edges.items():
            self.assertEqual((count, edges[b, a]), (1, 1))
        self.assertAlmostEqual(signed_volume, 8000)


if __name__ == '__main__':
    unittest.main()
