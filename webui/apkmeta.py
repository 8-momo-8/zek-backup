"""Pure-python binary AndroidManifest.xml + resources.arsc parsers.

No apktool/aapt needed: read strings + typed values straight out of the APK zip.
Extracts the <application> android:label and android:icon references,
resolves @string/ labels through the default-configuration string table,
and returns the icon drawable path inside the APK.
"""
import struct
import zipfile

UTF8_FLAG = 0x00000100
TYPE_REFERENCE = 0x01
TYPE_STRING = 0x03


def _u16(b, o): return struct.unpack_from('<H', b, o)[0]
def _u32(b, o): return struct.unpack_from('<I', b, o)[0]


def _parse_string_pool(data, offset):
    """Return (strings, end_offset) for a ResStringPool chunk at offset."""
    if offset < 0 or offset + 8 > len(data):
        return [], offset
    chunk_type = _u16(data, offset)
    if chunk_type != 0x0001:
        return [], offset
    header_size = _u16(data, offset + 2)
    size = _u32(data, offset + 4)
    string_count = _u32(data, offset + 8)
    flags = _u32(data, offset + 16)
    strings_start = _u32(data, offset + 20)
    is_utf8 = bool(flags & UTF8_FLAG)
    offsets = [_u32(data, offset + header_size + 4 * i) for i in range(string_count)]
    base = offset + strings_start
    out = []
    for off in offsets:
        p = base + off
        if is_utf8:
            # u8 len (possibly 2-byte), then u8 byte len, then bytes
            def _u8len(p):
                first = data[p]
                if first & 0x80:
                    return ((first & 0x7F) << 8) | data[p + 1], p + 2
                return first, p + 1
            _, p = _u8len(p)
            blen, p = _u8len(p)
            out.append(data[p:p + blen].decode('utf-8', 'replace'))
        else:
            first = _u16(data, p)
            if first & 0x8000:
                length = ((first & 0x7FFF) << 16) | _u16(data, p + 2)
                p += 4
            else:
                length = first
                p += 2
            out.append(data[p:p + length * 2].decode('utf-16-le', 'replace'))
    return out, offset + size


def parse_manifest_application(data):
    """Return dict with raw label/icon typed values from <application>, or None."""
    if len(data) < 8 or _u16(data, 0) != 0x0003:  # RES_XML_TYPE
        return None
    offset = 8
    strings = []
    result = None
    while offset + 8 <= len(data):
        ctype = _u16(data, offset)
        csize = _u32(data, offset + 4)
        if csize == 0:
            break
        if ctype == 0x0001:  # string pool
            strings, _ = _parse_string_pool(data, offset)
        elif ctype == 0x0102:  # start element
            # header(16) + attrExt: ns, name, attributeStart, attributeSize, attrCount, idIdx, classIdx, styleIdx
            name_idx = _u32(data, offset + 20)
            elem_name = strings[name_idx] if 0 <= name_idx < len(strings) else ''
            if elem_name == 'application':
                attr_start = _u16(data, offset + 24)
                attr_size = _u16(data, offset + 26)
                attr_count = _u16(data, offset + 28)
                attrs = {}
                base = offset + 16 + attr_start
                for i in range(attr_count):
                    a = base + i * attr_size
                    ns_idx = _u32(data, a)
                    aname_idx = _u32(data, a + 4)
                    raw_idx = _u32(data, a + 8)
                    dtype = data[a + 15]
                    dvalue = _u32(data, a + 16)
                    aname = strings[aname_idx] if 0 <= aname_idx < len(strings) else ''
                    attrs[aname] = {
                        'raw': strings[raw_idx] if 0 <= raw_idx < len(strings) else None,
                        'type': dtype, 'value': dvalue,
                        'ns': strings[ns_idx] if 0 <= ns_idx < len(strings) and ns_idx != 0xFFFFFFFF else None,
                    }
                result = attrs
                break
        offset += csize
    return result


def _parse_arsc(data):
    """Return {res_id: typed_value} for the default (first) config of each type.

    Typed values: ('str', text) | ('file', path) | ('ref', id) | ('other', raw).
    """
    out = {}
    if len(data) < 16:
        return out
    package_count = _u32(data, 8)
    offset = _u16(data, 2)  # first chunk after ResTable_header
    seen_packages = 0
    while seen_packages < package_count and offset + 8 <= len(data):
        if _u16(data, offset) != 0x0200:  # RES_TABLE_PACKAGE_TYPE — skip other chunks (string pools)
            csize = _u32(data, offset + 4)
            if csize == 0: break
            offset += csize
            continue
        seen_packages += 1
        if offset + 8 > len(data):
            break
        pkg_size = _u32(data, offset + 4)
        pkg_end = offset + pkg_size
        package_id = _u32(data, offset + 8)
        # ResTable_package: header(8) + id(4) + name(256 bytes char16[128])
        # then typeStrings, lastPublicType, keyStrings, lastPublicKey, typeIdOffset
        type_strings_off = _u32(data, offset + 12 + 256)
        key_strings_off = _u32(data, offset + 12 + 256 + 8)
        if type_strings_off == 0 or key_strings_off == 0:
            offset = pkg_end
            continue
        type_strings, _ = _parse_string_pool(data, offset + type_strings_off)
        key_strings, _ = _parse_string_pool(data, offset + key_strings_off)
        tp = offset + _u16(data, offset + 2)  # first chunk after package header
        while tp + 8 <= pkg_end:
            ctype = _u16(data, tp)
            csize = _u32(data, tp + 4)
            if csize == 0:
                break
            if ctype == 0x0201:  # ResTable_type
                # id u8, flags u8, reserved u16, entryCount u32, entriesStart u32, config@+20 (size u32 first)
                type_id = data[tp + 8]
                entry_count = _u32(data, tp + 12)
                entries_start = _u32(data, tp + 16)
                flags = data[tp + 9]
                is_complex = bool(flags & 0x0001)
                config_size = _u32(data, tp + 20) if csize >= 24 else 0
                if not is_complex and config_size >= 8:
                    offsets_base = tp + 20 + config_size
                    for idx in range(entry_count):
                        eoff = _u32(data, offsets_base + 4 * idx)
                        if eoff == 0xFFFFFFFF:
                            continue
                        ep = tp + entries_start + eoff
                        if ep + 16 > tp + csize:
                            continue
                        # ResTable_entry: size u16, flags u16, key u32 (8 bytes)
                        # Res_value:        size u16, res0 u8, dataType u8, data u32
                        key_idx = _u32(data, ep + 4)
                        vtype = data[ep + 11]
                        dvalue = _u32(data, ep + 12)
                        res_id = (package_id << 24) | (type_id << 16) | idx
                        key_name = key_strings[key_idx] if 0 <= key_idx < len(key_strings) else ''
                        if vtype == TYPE_STRING:
                            # value string is in the *global* pool — handled by caller via second pass
                            out[res_id] = ('str_idx', dvalue, key_name)
                        elif vtype == TYPE_REFERENCE:
                            out[res_id] = ('ref', dvalue, key_name)
                        else:
                            out[res_id] = ('other', dvalue, key_name)
            tp += csize
        offset = pkg_end
    return out


def adaptive_icon_refs(data):
    """Res ids referenced by <foreground>/<background> android:drawable in adaptive-icon xml."""
    refs = []
    if len(data) < 8 or _u16(data, 0) != 0x0003:
        return refs
    offset = 8
    strings = []
    while offset + 8 <= len(data):
        ctype = _u16(data, offset)
        csize = _u32(data, offset + 4)
        if csize == 0:
            break
        if ctype == 0x0001:
            strings, _ = _parse_string_pool(data, offset)
        elif ctype == 0x0102:
            name_idx = _u32(data, offset + 20)
            elem = strings[name_idx] if 0 <= name_idx < len(strings) else ''
            if elem in ('foreground', 'background', 'inset'):
                attr_start = _u16(data, offset + 24); attr_size = _u16(data, offset + 26); attr_count = _u16(data, offset + 28)
                base = offset + 16 + attr_start
                for i in range(attr_count):
                    a = base + i * attr_size
                    aname_idx = _u32(data, a + 4)
                    aname = strings[aname_idx] if 0 <= aname_idx < len(strings) else ''
                    if aname == 'drawable' and data[a + 15] == TYPE_REFERENCE:
                        refs.append(_u32(data, a + 16))
        offset += csize
    return refs


def read_apk_meta(apk_path):
    """Return {'label': str|None, 'icon_path': str|None} for an APK file."""
    result = {'label': None, 'icon_path': None}
    try:
        zf = zipfile.ZipFile(apk_path)
    except Exception:
        return result
    names = zf.namelist()
    # --- manifest
    app_attrs = None
    try:
        app_attrs = parse_manifest_application(zf.read('AndroidManifest.xml'))
    except Exception:
        app_attrs = None
    if not app_attrs:
        return result
    label_attr = app_attrs.get('label') or {}
    icon_attr = app_attrs.get('icon') or {}
    # --- arsc global pool + entries
    entries = {}
    global_strings = []
    try:
        arsc = zf.read('resources.arsc')
        global_strings, _ = _parse_string_pool(arsc, _u16(arsc, 2))
        entries = _parse_arsc(arsc)
    except Exception:
        arsc = b''
    def resolve(attr):
        if not attr:
            return None
        if attr.get('raw'):
            return ('str', attr['raw'])
        t, v = attr.get('type'), attr.get('value')
        if t == TYPE_STRING and v is not None and 0 <= v < len(global_strings):
            return ('str', global_strings[v])
        if t == TYPE_REFERENCE and v in entries:
            e = entries[v]
            if e[0] == 'str_idx' and 0 <= e[1] < len(global_strings):
                return ('str', global_strings[e[1]])
            if e[0] == 'ref' and e[1] in entries:
                e2 = entries[e[1]]
                if e2[0] == 'str_idx' and 0 <= e2[1] < len(global_strings):
                    return ('str', global_strings[e2[1]])
                return e2
            return e
        return None
    lab = resolve(label_attr)
    if lab and lab[0] == 'str':
        result['label'] = lab[1]
    ic = resolve(icon_attr)
    # icon values in arsc are file-type strings (path inside apk). TYPE_STRING here.
    icon_path = None
    if ic and ic[0] == 'str':
        cand = ic[1]
        result['icon_candidate'] = cand
        if cand in names:
            icon_path = cand
    if icon_path and icon_path.lower().endswith('.xml'):
        # adaptive icon definition — find a raster sibling with the same stem
        stem = icon_path.rsplit('.', 1)[0].split('/')[-1]
        pngs = [n for n in names if n.lower().endswith(('.png', '.webp')) and n.rsplit('.', 1)[0].split('/')[-1] == stem]
        if pngs:
            def _score2(n):
                boosted = 0
                for tag in ('xxxhdpi', 'xxhdpi', 'xhdpi'):
                    if tag in n: boosted -= 1000 + ('xxxhdpi', 'xxhdpi', 'xhdpi').index(tag)
                return (boosted, -zf.getinfo(n).file_size)
            icon_path = sorted(pngs, key=_score2)[0]
        else:
            icon_path = None
    if not icon_path:
        # fallback: largest launcher png/webp in mipmaps/drawables
        cands = [n for n in names if n.lower().endswith(('.png', '.webp'))
                 and ('launcher' in n.lower() or 'ic_icon' in n.lower() or '/icon' in n.lower())]
        def _score(n):
            boosted = 0
            for tag in ('xxxhdpi', 'xxhdpi', 'xhdpi'):
                if tag in n: boosted -= 1000 + ('xxxhdpi', 'xxhdpi', 'xhdpi').index(tag)
            return (boosted, -zf.getinfo(n).file_size)
        if cands:
            icon_path = sorted(cands, key=_score)[0]
    result['icon_path'] = icon_path
    # adaptive icon: follow foreground/background refs to concrete file paths
    result['icon_file_candidates'] = []
    xml_src = None
    if ic and ic[0] == 'str' and ic[1].lower().endswith('.xml') and ic[1] in names:
        xml_src = ic[1]
    elif icon_path and icon_path.lower().endswith('.xml'):
        xml_src = icon_path
    if xml_src:
        try:
            refs = adaptive_icon_refs(zf.read(xml_src))
            for rid in refs:
                e = entries.get(rid)
                if e and e[0] == 'str_idx' and 0 <= e[1] < len(global_strings):
                    result['icon_file_candidates'].append(global_strings[e[1]])
                elif e and e[0] == 'ref':
                    e2 = entries.get(e[1])
                    if e2 and e2[0] == 'str_idx' and 0 <= e2[1] < len(global_strings):
                        result['icon_file_candidates'].append(global_strings[e2[1]])
        except Exception:
            pass
    result['_zf_names'] = names
    return result
