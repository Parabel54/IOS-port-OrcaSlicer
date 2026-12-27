"""The native inspector must follow desktop setting ownership and locations."""
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('ios_settings_generator', ROOT/'scripts/generate_ios_settings.py')
generator = importlib.util.module_from_spec(spec)
spec.loader.exec_module(generator)


class DesktopSettingsTests(unittest.TestCase):
    def test_desktop_locations(self):
        locations, pages = generator.catalog()
        self.assertEqual(locations['0:layer_height'][:2], ('Quality', 'Layer height'))
        self.assertEqual(locations['0:post_process'][:2], ('Others', 'Post-processing Scripts'))
        self.assertEqual(locations['1:filament_type'][0], 'Filament')
        self.assertEqual(locations['2:nozzle_diameter'][0], 'Extruder')
        self.assertEqual(locations['2:machine_start_gcode'][0], 'Machine G-code')
        self.assertEqual(pages[0], ['Quality', 'Strength', 'Speed', 'Support', 'Multimaterial', 'Others'])
        self.assertEqual(len({item[2] for item in locations.values()}), len(locations))

    def test_loop_generated_motion_limits_keep_desktop_groups(self):
        locations, pages = generator.catalog()
        for axis in 'xyze':
            self.assertEqual(locations[f'2:machine_max_speed_{axis}'][:2], ('Motion ability', 'Speed limitation'))
            self.assertEqual(locations[f'2:machine_max_acceleration_{axis}'][:2], ('Motion ability', 'Acceleration limitation'))
            self.assertEqual(locations[f'2:machine_max_jerk_{axis}'][:2], ('Motion ability', 'Jerk limitation'))
        self.assertLess(pages[2].index('Extruder'), pages[2].index('Motion ability'))
        self.assertEqual(pages[2][-1], 'Notes')

    def test_type_one_prime_volumes_are_filament_settings_in_desktop_order(self):
        locations, _ = generator.catalog()
        regular = locations['1:filament_prime_volume']
        nozzle_change = locations['1:filament_prime_volume_nc']
        self.assertEqual(regular[:2], ('Multimaterial', 'Prime volume'))
        self.assertEqual(nozzle_change[:2], regular[:2])
        self.assertEqual(nozzle_change[2], regular[2] + 1)

    def test_filament_overrides_follow_cooling_and_keep_desktop_order(self):
        locations, pages = generator.catalog()
        self.assertEqual(pages[1], [
            'Filament', 'Cooling', 'Setting Overrides', 'Advanced',
            'Multimaterial', 'Dependencies', 'Notes',
        ])
        overrides = [(key, group) for key, (page, group, _) in locations.items()
                     if key.startswith('1:') and page == 'Setting Overrides']
        self.assertEqual(overrides, [
            ('1:filament_' + key, 'Retraction') for key in (
                'retraction_length', 'z_hop', 'z_hop_types', 'retract_lift_above',
                'retract_lift_below', 'retract_lift_enforce', 'retraction_speed',
                'deretraction_speed', 'retract_restart_extra', 'retraction_minimum_travel',
                'retract_when_changing_layer', 'wipe', 'wipe_distance', 'retract_before_wipe',
                'retract_after_wipe', 'long_retractions_when_cut', 'retraction_distances_when_cut',
            )
        ] + [
            ('1:filament_retract_length_toolchange', 'Retraction when switching material'),
            ('1:filament_retract_restart_extra_toolchange', 'Retraction when switching material'),
        ] + [('1:filament_ironing_' + key, 'Ironing') for key in ('flow', 'spacing', 'inset', 'speed')])

    def test_extruder_retraction_and_z_hop_follow_desktop_order(self):
        locations, _ = generator.catalog()
        groups = {
            'Retraction': ['retraction_length', 'retract_restart_extra', 'retraction_speed',
                           'deretraction_speed', 'retraction_minimum_travel',
                           'retract_when_changing_layer', 'wipe', 'wipe_distance',
                           'retract_before_wipe', 'retract_after_wipe'],
            'Z-Hop': ['retract_lift_enforce', 'z_hop_types', 'z_hop', 'travel_slope',
                      'retract_lift_above', 'retract_lift_below'],
        }
        order = [locations['2:extruder_offset'][2]]
        for group, keys in groups.items():
            for key in keys:
                page, name, position = locations['2:' + key]
                self.assertEqual((page, name), ('Extruder', group))
                order.append(position)
        order.append(locations['2:retract_length_toolchange'][2])
        self.assertEqual(order, list(range(order[0], order[0] + len(order))))

    def test_printer_advanced_rows_keep_their_group_when_appended_later(self):
        locations, _ = generator.catalog()
        for key in ('thumbnails', 'use_relative_e_distances', 'use_firmware_retraction',
                    'time_cost', 'build_plate_tilt_x', 'build_plate_tilt_y'):
            self.assertEqual(locations['2:' + key][:2], ('Basic information', 'Advanced'))
            self.assertLess(locations['2:' + key][2], locations['2:belt_printer'][2])
        self.assertEqual(locations['2:gcode_remap_x'][:2], ('Basic information', 'Machine frame transforms'))

    def test_objects_frequent_page_keeps_desktop_order_and_global_locations(self):
        locations, pages = generator.catalog()
        self.assertEqual(pages[3], ['Frequent'])
        frequent = [(key, group) for key, (page, group, _) in locations.items() if page == 'Frequent']
        self.assertEqual(frequent, [('3:' + key, '') for key in (
            'layer_height', 'sparse_infill_density', 'wall_loops', 'enable_support',
        )])
        self.assertEqual(locations['0:layer_height'][:2], ('Quality', 'Layer height'))
        self.assertEqual(locations['0:wall_loops'][:2], ('Strength', 'Walls'))

    def test_generated_catalog_is_current(self):
        source = (ROOT/'ios/OrcaSlicerApp/ProcessOptions.swift').read_text()
        expected = generator.generated()
        self.assertEqual(source.count(expected), 1)


if __name__ == '__main__':
    unittest.main()
