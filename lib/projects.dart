import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'claude.dart' show uuid4;

/// Proyectos de la lista de sesiones de TERMINAL: carpetas con nombre que agrupan sesiones.
/// Solo organizan la vista (las sesiones viven en el puente). Se guardan como JSON:
/// [{id, name, open, parent?, ids: [sessionId…]}]. Una sesión está en un proyecto como mucho; un proyecto
/// puede estar dentro de otro (`parent` = id del padre, null = raíz) y así arma subproyectos.
class SessionProjects extends ChangeNotifier {
  List<Map<String, dynamic>> list = [];

  /// Orden manual de las sesiones sueltas (ids); las que no figuran van primero.
  List<String> order = [];
  late final _prefs = SharedPreferencesAsync();

  Future<void> load() async {
    final ord = await _prefs.getString('session_order');
    if (ord != null) order = List<String>.from(jsonDecode(ord) as List);
    final raw = await _prefs.getString('session_projects');
    if (raw != null) {
      list = [
        for (final p in jsonDecode(raw) as List)
          {...p as Map<String, dynamic>, 'ids': List<String>.from(p['ids'] as List)},
      ];
      notifyListeners();
    }
  }

  void _save() {
    notifyListeners();
    _prefs.setString('session_projects', jsonEncode(list));
    _prefs.setString('session_order', jsonEncode(order));
  }

  /// Las sesiones sueltas [loose] en el orden manual (estable; las desconocidas van primero).
  List<Map<String, dynamic>> ordered(List<Map<String, dynamic>> loose) {
    final keyed = [for (var i = 0; i < loose.length; i++) (order.indexOf(loose[i]['id'] as String), i, loose[i])];
    keyed.sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
    return [for (final k in keyed) k.$3];
  }

  /// Pone [sid] justo antes/después de [target], sin agrupar. Si [target] está en un proyecto,
  /// [sid] entra a ese proyecto en esa posición; si no, queda suelta en el orden de [loose]
  /// (ids de las sueltas, en el orden en que se ven).
  void move(String sid, String target, {required bool after, required List<String> loose}) {
    if (sid == target) return;
    _take(sid);
    final p = of(target);
    if (p != null) {
      final ids = idsOf(p);
      ids.insert(ids.indexOf(target) + (after ? 1 : 0), sid);
    } else {
      final o = [...loose]..remove(sid);
      final at = o.indexOf(target);
      o.insert(at < 0 ? o.length : at + (after ? 1 : 0), sid);
      order = o;
    }
    _save();
  }

  Map<String, dynamic>? byId(String id) => list.where((p) => p['id'] == id).firstOrNull;

  /// Proyecto por nombre (sin distinguir mayúsculas), o null.
  Map<String, dynamic>? byName(String name) =>
      list.where((p) => '${p['name']}'.toLowerCase() == name.trim().toLowerCase()).firstOrNull;

  /// Proyecto que contiene la sesión [sid], o null.
  Map<String, dynamic>? of(String sid) => list.where((p) => (p['ids'] as List).contains(sid)).firstOrNull;

  List<String> idsOf(Map<String, dynamic> p) => p['ids'] as List<String>;

  /// Los nombres no llevan '/': es el separador de las rutas ("Padre/Hijo").
  static String clean(String name) => name.replaceAll('/', '-').trim();

  String? parentOf(Map<String, dynamic> p) => p['parent'] as String?;

  /// Subproyectos directos de [parent] (null = los de la raíz), en el orden de creación.
  List<Map<String, dynamic>> children(String? parent) => [
    for (final p in list)
      if (parentOf(p) == parent) p,
  ];

  /// ¿[id] es [ancestor] o está adentro de él (a cualquier profundidad)?
  bool isUnder(String id, String ancestor) {
    String? cur = id;
    for (var i = 0; cur != null && i <= list.length; i++) {
      if (cur == ancestor) return true;
      final p = byId(cur);
      cur = p == null ? null : parentOf(p);
    }
    return false;
  }

  int depthOf(Map<String, dynamic> p) {
    var d = 0;
    for (var q = parentOf(p); q != null && d <= list.length; d++) {
      q = byId(q) == null ? null : parentOf(byId(q)!);
    }
    return d;
  }

  /// "Padre/Hijo/Nieto" de un proyecto.
  String pathOf(Map<String, dynamic> p) {
    final names = <String>[];
    Map<String, dynamic>? q = p;
    for (var i = 0; q != null && i <= list.length; i++) {
      names.insert(0, '${q['name']}');
      q = parentOf(q) == null ? null : byId(parentOf(q)!);
    }
    return names.join('/');
  }

  /// Sesiones del proyecto y de todos sus subproyectos.
  int totalIn(Map<String, dynamic> p) =>
      idsOf(p).length + children(p['id'] as String).fold(0, (n, c) => n + totalIn(c));

  /// Un proyecto por id, por ruta ("Padre/Hijo", sin distinguir mayúsculas) o por nombre si es único.
  Map<String, dynamic>? resolve(String ref) {
    ref = ref.trim();
    if (ref.isEmpty) return null;
    final direct = byId(ref);
    if (direct != null) return direct;
    final parts = [
      for (final s in ref.split('/'))
        if (s.trim().isNotEmpty) s.trim().toLowerCase(),
    ];
    Map<String, dynamic>? cur;
    for (final part in parts) {
      cur = children(cur?['id'] as String?).where((c) => '${c['name']}'.toLowerCase() == part).firstOrNull;
      if (cur == null) break;
    }
    if (cur != null) return cur;
    if (parts.length == 1) {
      final same = list.where((c) => '${c['name']}'.toLowerCase() == parts[0]).toList();
      if (same.length == 1) return same[0];
    }
    return null;
  }

  /// Como [resolve], pero crea lo que falte de la ruta. Devuelve el id del último.
  String ensurePath(String path) {
    final found = resolve(path);
    if (found != null) return found['id'] as String;
    String? parent;
    for (final seg in path.split('/').map((s) => s.trim()).where((s) => s.isNotEmpty)) {
      final hit = children(parent).where((c) => '${c['name']}'.toLowerCase() == seg.toLowerCase()).firstOrNull;
      parent = hit?['id'] as String? ?? create(seg, const [], parent: parent);
    }
    if (parent == null) throw 'Nombre de proyecto vacío';
    return parent;
  }

  /// Mete el proyecto [id] adentro de [parent] (null = a la raíz). False si no existe o armaría un ciclo.
  bool moveProject(String id, String? parent) {
    final p = byId(id);
    if (p == null || (parent != null && (byId(parent) == null || isUnder(parent, id)))) return false;
    p['parent'] = parent;
    if (parent != null) byId(parent)!['open'] = true;
    _save();
    return true;
  }

  /// Proyecto nuevo con las sesiones [ids] (salen de donde estaban; vacío = proyecto vacío), opcionalmente
  /// dentro de [parent]. Devuelve su id.
  String create(String name, List<String> ids, {String? parent}) {
    name = clean(name);
    for (final s in ids) {
      _take(s);
    }
    final id = uuid4();
    list.add({
      'id': id,
      'name': name,
      'open': true,
      'parent': ?(parent != null && byId(parent) != null ? parent : null),
      'ids': [...ids],
    });
    _save();
    return id;
  }

  void _take(String sid) {
    for (final p in list) {
      idsOf(p).remove(sid);
    }
  }

  /// Mete la sesión en el proyecto (la saca del anterior).
  void add(String project, String sid) {
    final p = byId(project);
    if (p == null || idsOf(p).contains(sid)) return;
    _take(sid);
    idsOf(p).add(sid);
    p['open'] = true;
    _save();
  }

  /// Saca la sesión de su proyecto: vuelve a la lista suelta.
  void remove(String sid) {
    _take(sid);
    _save();
  }

  void rename(String project, String name) {
    byId(project)?['name'] = clean(name);
    _save();
  }

  /// Abre o pliega todos los proyectos de una.
  void setAllOpen(bool open) {
    for (final p in list) {
      p['open'] = open;
    }
    _save();
  }

  void toggle(String project) {
    final p = byId(project);
    if (p == null) return;
    p['open'] = p['open'] != true;
    _save();
  }

  /// Borra el proyecto; sus sesiones quedan sueltas (no se borran) y sus subproyectos suben un nivel.
  void delete(String project) {
    final up = byId(project)?['parent'];
    for (final c in children(project)) {
      c['parent'] = up;
    }
    list.removeWhere((p) => p['id'] == project);
    _save();
  }
}

final projects = SessionProjects()..load();
