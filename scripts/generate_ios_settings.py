#!/usr/bin/env python3
"""Regenerate iOS settings locations from desktop Orca's settings tabs."""
from pathlib import Path
import json
import re

ROOT = Path(__file__).resolve().parents[1]
CPP_LITERAL = r'"(?:\\.|[^"\\])*"' + r"|'(?:\\.|[^'\\\n])*'"


def read_source(path):
    source = (ROOT / path).read_text()
    return re.sub(f'({CPP_LITERAL})|/\\*.*?\\*/|//[^\\n]*', lambda match: match[1] or ' ', source, flags=re.S)


def function_body(source, name):
    start = re.search(r'(?:void|PageShp|std::vector<PublishablePrinterOption>&)\s+'
                      + re.escape(name) + r'\(', source).end()
    start = source.index('{', start)
    depth = 0
    # Ignore braces in translated labels, character literals and lambdas' strings.
    for match in re.finditer(CPP_LITERAL + r'|[{}]', source[start:]):
        token = match[0]
        if token == '{':
            depth += 1
        elif token == '}':
            depth -= 1
            if depth == 0:
                return source[start:start + match.end()]
    raise ValueError(f'Unclosed desktop settings function: {name}')


def expand_option_loops(body):
    vectors = {m[1]: re.findall(r'"([^"\n]+)"', m[2]) for m in
               re.finditer(r'std::vector<std::string>\s+(\w+)\s*\{([^}]+)\}', body)}
    pattern = r'for\s*\(const std::string\s*&\s*(\w+)\s*:\s*(\w+)\)\s*\{([^{}]+)\}'
    def expand(match):
        variable, vector, statements = match.groups()
        if vector not in vectors or 'append_option_line' not in statements:
            return match[0]
        result = ''.join(re.sub(r'\b' + variable + r'\b', json.dumps(value), statements) for value in vectors[vector])
        return re.sub(r'"([^"\n]*)"\s*\+\s*"([^"\n]*)"', lambda m: json.dumps(m[1] + m[2]), result)
    return re.sub(pattern, expand, body)


def filament_overrides_body(source):
    body = function_body(source, 'TabFilament::add_filament_overrides_page')
    pattern = (r'for\s*\(const std::string (\w+)\s*:\s*\{([^}]+)\}\)\s*'
               r'append_(?:retraction|ironing)_option\((?:(\w+),\s*)?\1,\s*extruder_idx\);')

    def expand(match):
        group = match[3] or 'ironing_optgroup'
        return ''.join(f'{group}->append_single_option_line({key});'
                       for key in re.findall(r'"[a-z][a-z0-9_]+"', match[2]))

    return re.sub(pattern, expand, body)


def expand_printer_retraction_loops(body, source):
    pattern = (r'for\s*\(const PublishablePrinterOption& (\w+)\s*:\s*(publishable_printer_\w+_options)\(\)\)\s*'
               r'(\w+)->append_single_option_line\(\1\.key,\s*\1\.icon,\s*extruder_idx\);')

    def expand(match):
        options = function_body(source, match[2])
        return ''.join(f'{match[3]}->append_single_option_line({key});'
                       for key in re.findall(r'\{\s*("[a-z][a-z0-9_]+")\s*,', options))

    return re.sub(pattern, expand, body)


def catalog():
    source = read_source('src/slic3r/GUI/Tab.cpp')
    publish_source = read_source('src/libslic3r/PublishSettings.cpp')
    groups, pages, seen = {}, {}, set()
    functions = [(0, 'TabPrint::build'), (1, 'TabFilament::build'),
                 (2, 'TabPrinter::build_fff'), (2, 'TabPrinter::build_kinematics_page'),
                 (2, 'TabPrinter::build_unregular_pages'), (3, 'TabPrintModel::build')]
    pattern = re.compile(
        r'add_options_page\(L\("(?P<page>[^"]+)"\)|'
        r'(?P<group_var>\w+)\s*=\s*\w+->new_optgroup\((?:L\()?"(?P<group>[^"]*)"|'
        r'(?P<direct_var>\w+)->(?:append_single_option_line|get_option)\(\s*"(?P<direct_key>[a-z][a-z0-9_]+)"|'
        r'(?:append_option_line|create_line_with_widget)\(\s*(?P<helper_var>\w+)(?:\.get\(\))?\s*,\s*'
        r'"(?P<helper_key>[a-z][a-z0-9_]+)"'
    )
    for scope, function in functions:
        body = expand_option_loops(function_body(source, function))
        if function == 'TabFilament::build':
            body = body.replace('add_filament_overrides_page();', filament_overrides_body(source))
        if function == 'TabPrinter::build_unregular_pages':
            body = expand_printer_retraction_loops(body, publish_source)
        page = 'Other'
        group_names = {}
        pages.setdefault(scope, [])
        for match in pattern.finditer(body):
            if match['page']:
                page = match['page']
                group_names.clear()
                if page not in pages[scope]:
                    pages[scope].append(page)
            elif match['group'] is not None:
                group_names[match['group_var']] = match['group']
                groups.setdefault((scope, page, match['group']), [])
            else:
                key = f"{scope}:{match['direct_key'] or match['helper_key']}"
                group = group_names[match['direct_var'] or match['helper_var']]
                if key not in seen:
                    groups[scope, page, group].append(key)
                    seen.add(key)
    # A group can receive rows after the next group has been declared.
    locations = {}
    for (_, page, group), keys in groups.items():
        for key in keys:
            locations[key] = (page, group, len(locations))
    # Desktop inserts dynamic printer pages into m_pages, rather than appending
    # them in function-definition order (build_unregular_pages).
    pages[2] = ['Basic information', 'Machine G-code', 'Multimaterial', 'Extruder', 'Motion ability', 'Notes']
    return locations, pages


def generated():
    locations, pages = catalog()
    return '''// Generated from desktop settings tabs; regenerate with scripts/generate_ios_settings.py.
enum DesktopSettings {
    struct Location { let page: String; let group: String; let order: Int }
    static func location(_ entry: ConfigOptionEntry) -> Location {
        locations["\\(entry.scope):\\(entry.key)"] ?? Location(page: entry.displayCategory, group: "Additional settings", order: 10000)
    }
    static func pageOrder(_ page: String, scope: Int) -> Int {
        pages[scope]?.firstIndex(of: page) ?? 10000
    }
    static func objectShortcut(_ entry: ConfigOptionEntry) -> Location? {
        locations["3:\\(entry.key)"]
    }
    static let objectShortcutPage = ''' + json.dumps(pages[3][0]) + '''
    static let pages: [Int: [String]] = [
''' + ''.join(f'        {k}: {json.dumps(v)},\n' for k, v in pages.items() if k != 3) + '''    ]
    static let locations: [String: Location] = [
''' + ''.join('        ' + json.dumps(k) + ': Location(page: ' + json.dumps(v[0]) + ', group: ' + json.dumps(v[1]) + ', order: ' + str(v[2]) + '),\n' for k, v in locations.items()) + '    ]\n}\n'


if __name__ == '__main__':
    path = ROOT / 'ios/OrcaSlicerApp/ProcessOptions.swift'
    source = path.read_text()
    start = source.index('// Generated from desktop ')
    end = source.index('\n/// Native hook configuration', start)
    path.write_text(source[:start] + generated() + source[end:])
