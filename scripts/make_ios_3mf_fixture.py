#!/usr/bin/env python3
"""Create model and preset fixtures for native mobile import and slicing tests."""
import argparse
import json
import math
from pathlib import Path
import struct
import zipfile


CORE_NAMESPACE = 'http://schemas.microsoft.com/3dmanufacturing/core/2015/02'
MODEL_ENTRY = '3D/3dmodel.model'
CUBE_VERTICES = [(0, 0, 0), (20, 0, 0), (20, 20, 0), (0, 20, 0),
                 (0, 0, 20), (20, 0, 20), (20, 20, 20), (0, 20, 20)]
CUBE_TRIANGLES = [(0, 2, 1), (0, 3, 2), (4, 5, 6), (4, 6, 7),
                  (0, 1, 5), (0, 5, 4), (1, 2, 6), (1, 6, 5),
                  (2, 3, 7), (2, 7, 6), (3, 0, 4), (3, 4, 7)]


def cube_mesh():
    vertices = ''.join(f'<vertex x="{x}" y="{y}" z="{z}"/>' for x, y, z in CUBE_VERTICES)
    triangles = ''.join(f'<triangle v1="{a}" v2="{b}" v3="{c}"/>' for a, b, c in CUBE_TRIANGLES)
    return f'<mesh><vertices>{vertices}</vertices><triangles>{triangles}</triangles></mesh>'


def deflated_entry(name):
    entry = zipfile.ZipInfo(name)
    entry.compress_type = zipfile.ZIP_DEFLATED
    return entry


def write_package_manifest(archive):
    archive.writestr(deflated_entry('[Content_Types].xml'), '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/><Default Extension="bin" ContentType="application/octet-stream"/></Types>')
    archive.writestr(deflated_entry('_rels/.rels'), '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Target="/3D/3dmodel.model" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/></Relationships>')


def create_fixture(path, padding_mib=0):
    model = ('<?xml version="1.0" encoding="UTF-8"?>'
             f'<model unit="millimeter" xml:lang="en-US" xmlns="{CORE_NAMESPACE}">'
             '<metadata name="Application">OrcaSlicer-2.5.1</metadata>'
             f'<resources><object id="1" type="model" name="Orca import regression">{cube_mesh()}</object></resources>'
             '<build><item objectid="1" transform="1 0 0 0 1 0 0 0 1 0 0 0"/></build></model>')
    with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        write_package_manifest(archive)
        archive.writestr(MODEL_ENTRY, model)
        archive.writestr('Metadata/project_settings.config', json.dumps({'layer_height': '0.16'}))
        # Exercise document staging and ZIP offsets beyond 100 MB without a
        # huge mesh or a huge in-memory buffer. This is not a mesh stress test.
        if padding_mib:
            padding = zipfile.ZipInfo('Metadata/import-regression.bin')
            padding.compress_type = zipfile.ZIP_STORED
            with archive.open(padding, 'w') as stream:
                chunk = bytes(1024 * 1024)
                for _ in range(padding_mib):
                    stream.write(chunk)


def quad_xml(a, b, c, d):
    return f'<triangle v1="{a}" v2="{b}" v3="{c}"/>\n<triangle v1="{a}" v2="{c}" v3="{d}"/>\n'


def create_dense_mesh_fixture(path, subdivisions):
    """Write a closed 20 mm box with two tessellated faces joined at the perimeter."""
    columns = subdivisions + 1
    grid_vertices = columns * columns
    coordinates = [f'{20 * step / subdivisions:.10f}' for step in range(columns)]
    with zipfile.ZipFile(path, 'w') as archive:
        write_package_manifest(archive)
        with archive.open(deflated_entry(MODEL_ENTRY), 'w') as stream:
            stream.write(('<?xml version="1.0" encoding="UTF-8"?>\n'
                          f'<model unit="millimeter" xml:lang="en-US" xmlns="{CORE_NAMESPACE}">\n'
                          '<metadata name="Application">OrcaSlicer-2.5.1</metadata>\n'
                          '<resources><object id="1" type="model" name="Dense box"><mesh><vertices>\n').encode('ascii'))
            for z in (coordinates[0], coordinates[-1]):
                for y in coordinates:
                    stream.write(''.join(f'<vertex x="{x}" y="{y}" z="{z}"/>\n' for x in coordinates).encode('ascii'))

            stream.write(b'</vertices><triangles>\n')
            # Reverse the bottom grid's winding so both faces point outwards.
            for offset, first, second in ((0, columns, 1), (grid_vertices, 1, columns)):
                for row in range(subdivisions):
                    start = offset + row * columns
                    stream.write(''.join(quad_xml(a, a + first, a + first + second, a + second)
                                         for a in range(start, start + subdivisions)).encode('ascii'))

            # Walk the bottom perimeter counterclockwise and connect each segment to the top grid.
            last_row = subdivisions * columns
            perimeter = ((0, 1), (subdivisions, columns), (last_row + subdivisions, -1), (last_row, -columns))
            for start, step in perimeter:
                stream.write(''.join(quad_xml(a, a + step, a + step + grid_vertices, a + grid_vertices)
                                     for a in range(start, start + step * subdivisions, step)).encode('ascii'))
            stream.write(b'</triangles></mesh></object></resources><build><item objectid="1"/></build></model>\n')


def create_slic3r_fixtures(directory):
    applications = {
        'orca-snapshot-project.3mf': 'OrcaSlicer-02.08.01.55',
        'prusa-project.3mf': 'PrusaSlicer-2.9.0',
        'slic3r-no-application.3mf': None,
    }
    for filename, application in applications.items():
        generator = f'<metadata name="Application">{application}</metadata>' if application else ''
        model = ('<?xml version="1.0" encoding="UTF-8"?>'
                 f'<model unit="millimeter" xml:lang="en-US" xmlns="{CORE_NAMESPACE}" '
                 'xmlns:slic3rpe="http://schemas.slic3r.org/3mf/2017/06">'
                 '<metadata name="slic3rpe:Version3mf">1</metadata>'
                 f'{generator}<resources><object id="1" type="model">{cube_mesh()}</object></resources>'
                 '<build><item objectid="1" transform="1 0 0 0 1 0 0 0 1 0 0 0" printable="1"/>'
                 '<item objectid="1" transform="1 0 0 0 1 0 0 0 1 30 0 0" printable="1"/></build></model>')
        model_config = ('<?xml version="1.0" encoding="UTF-8"?>'
                        '<config><object id="1" instances_count="2">'
                        '<metadata type="object" key="wall_loops" value="5"/>'
                        f'<volume firstid="0" lastid="{len(CUBE_TRIANGLES) - 1}">'
                        '<metadata type="volume" key="volume_type" value="ModelPart"/>'
                        '</volume></object></config>')
        with zipfile.ZipFile(directory / filename, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
            write_package_manifest(archive)
            archive.writestr(MODEL_ENTRY, model)
            archive.writestr('Metadata/Slic3r_PE_model.config', model_config)
            archive.writestr('Metadata/Slic3r_PE.config',
                             '; generated for native iOS import tests\n\n; layer_height = 0.09\n; wall_loops = 9\n')


def create_model_export_fixture(path):
    # One 20 mm cube, a partially intersecting negative volume, and a
    # modifier spaced far away so accidental export changes the bounds.
    vertices = [(x + dx, y + dy, z + dz)
                for dx, dy, dz in ((0, 0, 0), (10, 5, -5), (60, 0, 0))
                for x, y, z in CUBE_VERTICES]
    triangles = [(a + offset, b + offset, c + offset)
                 for offset in (0, 8, 16) for a, b, c in CUBE_TRIANGLES]
    vertex_xml = ''.join(f'<vertex x="{x}" y="{y}" z="{z}"/>' for x, y, z in vertices)
    triangle_xml = ''.join(f'<triangle v1="{a}" v2="{b}" v3="{c}"/>' for a, b, c in triangles)
    model = (f'<model unit="millimeter" xmlns="{CORE_NAMESPACE}">'
             f'<resources><object id="1" type="model"><mesh><vertices>{vertex_xml}</vertices>'
             f'<triangles>{triangle_xml}</triangles></mesh></object></resources>'
             '<build><item objectid="1"/></build></model>')
    volumes = ''.join(
        f'<volume firstid="{i * 12}" lastid="{i * 12 + 11}">'
        f'<metadata type="volume" key="volume_type" value="{kind}"/></volume>'
        for i, kind in enumerate(("ModelPart", "NegativeVolume", "ParameterModifier"))
    )
    with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        write_package_manifest(archive)
        archive.writestr(MODEL_ENTRY, '<?xml version="1.0"?>' + model)
        archive.writestr('Metadata/Slic3r_PE_model.config',
                         '<?xml version="1.0"?><config><object id="1" instances_count="1">'
                         '<metadata type="object" key="name" value="Export cube.STL"/>'
                         f'{volumes}</object></config>')


def create_support_reference_fixture(path):
    # Match the desktop reference solid. The X-Z outline has two 19 mm
    # overhangs at Z=20, and is extruded 16 mm parallel to Y.
    outline = [(-5, 0), (5, 0), (5, 20), (24, 20), (24, 26), (-24, 26), (-24, 20), (-5, 20)]
    vertices = [(x, y, z) for y in (-8, 8) for x, z in outline]
    front = [(0, 1, 2), (0, 2, 7), (2, 3, 4), (2, 4, 5), (2, 5, 7), (7, 5, 6)]
    offset = len(outline)
    triangles = front + [(c + offset, b + offset, a + offset) for a, b, c in front]
    for i in range(offset):
        j = (i + 1) % offset
        triangles.extend([(i, i + offset, j + offset), (i, j + offset, j)])

    with path.open('wb') as stl:
        stl.write(bytes(80))
        stl.write(struct.pack('<I', len(triangles)))
        for indices in triangles:
            a, b, c = [vertices[i] for i in indices]
            u = [b[i] - a[i] for i in range(3)]
            v = [c[i] - a[i] for i in range(3)]
            normal = [u[i - 2] * v[i - 1] - u[i - 1] * v[i - 2] for i in range(3)]
            length = math.sqrt(sum(component * component for component in normal))
            stl.write(struct.pack('<12fH', *(component / length for component in normal), *a, *b, *c, 0))


def create_preset_fixtures(directory):
    printer = {'name': 'iOS imported printer', 'version': '2.5.1', 'from': 'User', 'type': 'machine',
               'inherits': '', 'printer_settings_id': 'iOS imported printer', 'printer_technology': 'FFF',
               'nozzle_diameter': ['0.4'], 'printable_area': ['0x0', '220x0', '220x220', '0x220']}
    filament = {'name': 'iOS imported PLA', 'version': '2.5.1', 'from': 'User', 'type': 'filament',
                'inherits': '', 'filament_settings_id': ['iOS imported PLA'], 'filament_type': ['PLA'],
                'filament_diameter': ['1.75']}
    with zipfile.ZipFile(directory / 'mobile-presets.orca_bundle', 'w') as archive:
        archive.writestr('printer.json', json.dumps(printer))
        archive.writestr('filament.json', json.dumps(filament))
    cloud = []
    process = {'name': 'iOS imported process', 'version': '2.5.1', 'from': 'User', 'type': 'print',
               'inherits': '', 'print_settings_id': 'iOS imported process', 'layer_height': '0.2'}
    for index, content in enumerate([printer, filament, process]):
        content = dict(content)
        content['name'] = content['name'].replace('imported', 'cloud')
        if index == 0:
            content['type'] = 'printer'
            content['printer_settings_id'] = content['name']
        elif index == 1:
            content['filament_settings_id'] = [content['name']]
        else:
            content['print_settings_id'] = content['name']
        cloud.append({'id': f'00000000-0000-4000-8000-{index + 1:012d}', 'name': content['name'],
                      'updated_time': 42, 'content': content})
    (directory / 'cloud-presets.json').write_text(json.dumps(cloud))

    def recovery_record(index, original, name, **settings):
        content = dict(original, name=name, **settings)
        return {'id': f'00000000-0000-4000-8000-{index:012d}', 'name': name,
                'updated_time': 43, 'content': content}

    recovery = [
        recovery_record(11, printer, printer['name'], printable_height='100'),
        recovery_record(12, filament, 'iOS missing-base PLA', inherits='Missing preset base'),
        recovery_record(13, process, 'iOS invalid-version process', version='not-a-version'),
        recovery_record(14, process, 'iOS recovered child process', inherits='iOS recovered base process',
                        print_settings_id='iOS recovered child process', layer_height='0.16'),
        recovery_record(17, process, 'Existing Legacy Process', layer_height='0.32'),
        recovery_record(16, process, 'iOS foreign owner process', user_id='other-owner'),
        recovery_record(15, process, 'iOS recovered base process', print_settings_id='iOS recovered base process'),
    ]
    (directory / 'cloud-presets-recovery.json').write_text(json.dumps(recovery))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('path', type=Path)
    parser.add_argument('--padding-mib', type=int, choices=range(0, 101), default=0)
    parser.add_argument('--mesh-subdivisions', type=int, metavar='N',
                        help='also generate dense-mesh.3mf with N subdivisions along each grid axis')
    arguments = parser.parse_args()
    if arguments.mesh_subdivisions is not None and arguments.mesh_subdivisions < 1:
        parser.error('--mesh-subdivisions must be positive')
    create_fixture(arguments.path, arguments.padding_mib)
    if arguments.mesh_subdivisions is not None:
        create_dense_mesh_fixture(arguments.path.parent / 'dense-mesh.3mf', arguments.mesh_subdivisions)
    create_slic3r_fixtures(arguments.path.parent)
    create_model_export_fixture(arguments.path.parent / 'model-export.3mf')
    create_support_reference_fixture(arguments.path.parent / 'support-reference.stl')
    create_preset_fixtures(arguments.path.parent)
