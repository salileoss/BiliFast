// The public AnalysisContextCollection keeps linked summaries in memory only. A file byte store under
// .dart_tool/codemap/ lets the next run skip linking Flutter and the app again: a warm `uses` resolves its
// first file in about a second instead of thirteen.
// ignore_for_file: implementation_imports

import 'dart:io';

import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/src/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/src/dart/analysis/file_byte_store.dart';
import 'package:path/path.dart' as p;

import 'find.dart';
import 'index.dart';
import 'output.dart';

/// Every reference to the declaration [query] names, grouped by file, library code first.
///
/// Candidates are the files whose identifiers include the name; only those are resolved, and only references
/// whose element is the declaration itself are kept.
Future<List<String>> usesLines(
  CodeIndex index,
  String query, {
  String? at,
  bool withTests = true,
  bool testsOnly = false,
  required int max,
  required StringSink err,
}) async {
  if (testsOnly && !withTests) throw CodemapError('--no-tests and --tests-only exclude each other');
  final workspace = index.workspace;
  var found = findDecls(index, query);
  if (found.isEmpty) {
    throw CodemapError('no declaration named $query; try: find --like ${query.substring(query.indexOf('.') + 1)}');
  }
  if (at != null) {
    final colon = at.lastIndexOf(':');
    final line = colon < 0 ? null : int.tryParse(at.substring(colon + 1));
    if (line == null) throw CodemapError('--at takes path:line');
    final path = workspace.rel(at.substring(0, colon));
    found = found.where((f) => f.path == path && f.decl.line == line).toList();
    if (found.isEmpty) throw CodemapError('no declaration of $query at $at; see: find $query');
  }
  // A getter and its setter share a key, so a property is one target.
  final targets = {
    for (final f in found)
      (path: f.path, container: f.decl.container, name: f.decl.name, constructor: f.decl.kind == 'constructor'),
  };
  if (targets.length > 1) {
    final lines = <String>[];
    addCapped(lines, found.map(foundLine).toList(), max);
    throw CodemapError('${targets.length} declarations match $query; pick one with --at path:line', lines: lines);
  }

  // A constructor is called by its class's name too: `Foo()`, and `super()` in a class that names Foo.
  final mentioned = {
    for (final t in targets) ...[t.name, if (t.constructor) t.container],
  };
  final candidates = [
    for (final MapEntry(key: path, value: file) in index.files.entries)
      if (mentioned.any(file.mentions) && (testsOnly ? workspace.isTest(path) : withTests || !workspace.isTest(path)))
        path,
  ]..sort(workspace.compare);
  final sdk = findDartSdk();
  if (sdk == null) throw CodemapError('no Dart SDK found; set CODEMAP_DART_SDK or FLUTTER_ROOT', exitCode: 1);
  final target = targets.single;

  final watch = Stopwatch()..start();
  final resolver = Resolver.open(workspace, sdkPath: sdk);
  final references = <Reference>[];
  final unresolved = <String>[];
  final overrides = <({DeclKey key, int line})>[];
  List<DeclKey>? overridden;
  try {
    // Its own file says whether the target is an instance member, so overrides apply, and what it overrides.
    if (target.container.isNotEmpty && !target.constructor) {
      final own = await resolver.resolve(target.path);
      if (own != null) overridden = overriddenBy(own, target, workspace);
    }
    final type = (path: target.path, name: target.container);
    for (final path in candidates) {
      final unit = await resolver.resolve(path);
      if (unit == null) {
        unresolved.add(path);
        continue;
      }
      references.addAll(referencesIn(unit, path, workspace, {target.name}));
      if (overridden != null) overrides.addAll(overridesIn(unit, path, type, target.name, workspace));
    }
  } finally {
    await resolver.close();
  }
  err.writeln(
    'codemap uses: ${plural(candidates.length, 'candidate file')} resolved in '
    '${(watch.elapsedMilliseconds / 1000).toStringAsFixed(2)} s',
  );

  final overrideKeys = {for (final o in overrides) o.key};
  final exact = references.where((r) => r.keys.contains(target)).toList();
  final through = references.where((r) => !r.keys.contains(target) && r.keys.any(overrideKeys.contains)).toList();
  final files = exact.map((r) => r.path).toSet().length;
  final inTests = exact.where((r) => workspace.isTest(r.path)).length;
  final decl = found.first;
  final lines = [
    '${decl.decl.kind} ${decl.decl.qualified}  ${decl.path}:${decl.decl.line}',
    if (overridden != null)
      for (final o in overridden) 'overrides ${_located(index, o)}',
    '${plural(exact.length, 'reference')} in ${plural(files, 'file')}'
        '${withTests && !testsOnly ? ', $inTests in tests' : ''}'
        '${overridden == null ? '' : '; ${plural(overrides.length, 'override')}, '
                  '${plural(through.length, 'call')} through overrides'}',
  ];
  if (unresolved.isNotEmpty) {
    lines.add('not resolved (${unresolved.length}):');
    addCapped(lines, [for (final u in unresolved) '  $u'], max);
  }
  lines.addAll(_grouped(exact, max));
  if (overridden != null) {
    lines.add('overridden in ${overrides.length}${overrides.isEmpty ? '' : ':'}');
    addCapped(lines, [for (final o in overrides) '  ${o.key.path}:${o.line} ${o.key.container}.${o.key.name}'], max);
    lines.add('calls through overrides (${through.length})${through.isEmpty ? '' : ':'}');
    lines.addAll(_grouped(through, max));
  }
  return lines;
}

/// `Type.member at path:line`, or `(outside the repo)` for a declaration in the SDK or a package.
String _located(CodeIndex index, DeclKey key) {
  final name = key.container.isEmpty ? key.name : '${key.container}.${key.name}';
  final decl = index.files[key.path]?.decls.where((d) => d.container == key.container && d.name == key.name);
  if (decl == null || decl.isEmpty) return '$name (outside the repo)';
  return '$name at ${key.path}:${decl.first.line}';
}

/// References grouped by file, each line `path:line  in X`, same-line repeats folded into `(xN)`.
List<String> _grouped(List<Reference> references, int max) {
  final byFile = <String, List<Reference>>{};
  for (final r in references) {
    byFile.putIfAbsent(r.path, () => []).add(r);
  }
  final lines = <String>[];
  var shownLines = 0;
  var shown = 0;
  for (final MapEntry(key: path, value: refs) in byFile.entries) {
    if (shownLines >= max) break;
    lines.add('$path (${refs.length})');
    for (var i = 0; i < refs.length && shownLines < max; shownLines++) {
      final r = refs[i];
      final sameLine = refs
          .skip(i)
          .takeWhile((o) => o.line == r.line && o.enclosing == r.enclosing && o.mark == r.mark)
          .length;
      lines.add(
        '  ${r.path}:${r.line}  in ${r.enclosing}${r.mark == null ? '' : '  ${r.mark}'}'
        '${sameLine > 1 ? '  (x$sameLine)' : ''}',
      );
      i += sameLine;
      shown += sameLine;
    }
  }
  if (references.length > shown) lines.add('+${references.length - shown} more');
  return lines;
}

/// The Dart SDK the analyzer resolves against: the one running codemap, else Flutter's.
String? findDartSdk() {
  bool isSdk(String dir) =>
      File(p.join(dir, 'version')).existsSync() && Directory(p.join(dir, 'lib', 'core')).existsSync();
  final env = Platform.environment;
  for (final candidate in [
    env['CODEMAP_DART_SDK'],
    p.dirname(p.dirname(Platform.resolvedExecutable)),
    // Under `flutter test` the executable is flutter_tester, which sits outside the SDK.
    if (env['FLUTTER_ROOT'] case final flutter?) p.join(flutter, 'bin', 'cache', 'dart-sdk'),
  ]) {
    if (candidate != null && isSdk(candidate)) return candidate;
  }
  return null;
}

/// A declaration as the analyzer's elements name it: the declaring file, the enclosing type and the name.
typedef DeclKey = ({String path, String container, String name, bool constructor});

class Resolver {
  Resolver._(this.workspace, this._collection, this._store, this._cache);

  factory Resolver.open(Workspace workspace, {required String sdkPath}) {
    final cache = Directory(p.join(workspace.root, '.dart_tool', 'codemap', 'analyzer'));
    _trim(cache);
    cache.createSync(recursive: true);
    final store = FileByteStore(cache.path);
    final collection = AnalysisContextCollectionImpl(
      // The app's analysis_options.yaml excludes packages/**, so each package is named to get its own context.
      includedPaths: [workspace.root, for (final dir in Workspace.packageDirs(workspace.root)) workspace.abs(dir)],
      sdkPath: sdkPath,
      byteStore: store,
    );
    return Resolver._(workspace, collection, store, cache);
  }

  static const _cacheLimit = 1 << 30;

  final Workspace workspace;
  final AnalysisContextCollectionImpl _collection;
  final FileByteStore _store;
  final Directory _cache;

  File get _written => File(p.join(_cache.path, 'written.txt'));

  /// Old summaries are never removed one by one, so the cache starts over once a gigabyte has been written to it.
  static void _trim(Directory cache) {
    final written = File(p.join(cache.path, 'written.txt'));
    if (!written.existsSync()) return;
    if ((int.tryParse(written.readAsStringSync().trim()) ?? 0) > _cacheLimit) {
      cache.deleteSync(recursive: true);
    }
  }

  Future<ResolvedUnitResult?> resolve(String rel) async {
    final path = workspace.abs(rel);
    try {
      final result = await _collection.contextFor(path).currentSession.getResolvedUnit(path);
      return result is ResolvedUnitResult ? result : null;
    } on StateError {
      return null;
    }
  }

  Future<void> close() async {
    // The store writes in the background, and on Windows its flush() doesn't wait.
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (_store.pendingWriteCount > 0 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final before = _written.existsSync() ? int.tryParse(_written.readAsStringSync().trim()) ?? 0 : 0;
    _written.writeAsStringSync('${before + _store.writeBytes}');
    await _collection.dispose();
  }
}

class Reference {
  Reference(this.path, this.line, this.enclosing, this.mark, this.keys);

  final String path;
  final int line;
  final String enclosing;

  /// `extends`, `implements`, `with` or `on` when the reference names a supertype.
  final String? mark;

  /// The declarations the reference resolves to.
  final Set<DeclKey> keys;
}

/// The key of a top-level or member declaration, or null for anything else (locals, parameters).
DeclKey? keyOf(Element element, Workspace workspace, Map<String, String> paths) {
  final e = element.baseElement.nonSynthetic;
  final name = e.name;
  if (name == null) return null;
  final source = e.firstFragment.libraryFragment?.source.fullName;
  if (source == null) return null;
  final container = switch (e.enclosingElement) {
    LibraryElement() => '',
    InstanceElement(:final name?) => name,
    _ => null,
  };
  if (container == null) return null;
  final path = paths.putIfAbsent(source, () => workspace.rel(source));
  return (path: path, container: container, name: name, constructor: e is ConstructorElement);
}

/// The references in [unit] to declarations named one of [names], in source order.
List<Reference> referencesIn(ResolvedUnitResult unit, String rel, Workspace workspace, Set<String> names) {
  final paths = <String, String>{};
  final collector = _Collector((element) {
    final name = element.baseElement.nonSynthetic.name;
    return name == null || !names.contains(name) ? null : keyOf(element, workspace, paths);
  });
  unit.unit.accept(collector);
  final offsets = collector.found.keys.toList()..sort();
  return [
    for (final offset in offsets)
      Reference(
        rel,
        unit.lineInfo.getLocation(offset).lineNumber,
        enclosingLabel(collector.found[offset]!.node),
        collector.found[offset]!.mark,
        collector.found[offset]!.keys,
      ),
  ];
}

typedef _Type = ({String name, InterfaceElement? element, List<ClassMember> members});

_Type? _typeOf(CompilationUnitMember node) => switch (node) {
  ClassDeclaration() => (
    name: node.namePart.typeName.lexeme,
    element: node.declaredFragment?.element,
    members: node.body.members,
  ),
  MixinDeclaration() => (name: node.name.lexeme, element: node.declaredFragment?.element, members: node.body.members),
  EnumDeclaration() => (
    name: node.namePart.typeName.lexeme,
    element: node.declaredFragment?.element,
    members: node.body.members,
  ),
  ExtensionTypeDeclaration() => (
    name: node.namePart.typeName.lexeme,
    element: node.declaredFragment?.element,
    members: node.body.members,
  ),
  _ => null,
};

/// The name token of the instance member [name] that [members] declare, or null when they declare none.
Token? _instanceMember(List<ClassMember> members, String name) {
  for (final member in members) {
    switch (member) {
      case MethodDeclaration(isStatic: false) when member.name.lexeme == name:
        return member.name;
      case FieldDeclaration(isStatic: false):
        for (final v in member.fields.variables) {
          if (v.name.lexeme == name) return v.name;
        }
      default:
    }
  }
  return null;
}

bool _isSubtypeOf(InterfaceElement element, ({String path, String name}) type, Workspace workspace) {
  final paths = <String, String>{};
  return element.allSupertypes.any((t) {
    final source = t.element.firstFragment.libraryFragment.source.fullName;
    return t.element.name == type.name && paths.putIfAbsent(source, () => workspace.rel(source)) == type.path;
  });
}

/// What the instance member [target] overrides in its type's supertypes; null when it is not an instance member
/// of a class, mixin, enum or extension type.
List<DeclKey>? overriddenBy(ResolvedUnitResult unit, DeclKey target, Workspace workspace) {
  for (final declaration in unit.unit.declarations) {
    final type = _typeOf(declaration);
    if (type == null || type.name != target.container) continue;
    final element = type.element;
    if (element == null || _instanceMember(type.members, target.name) == null) return null;
    final paths = <String, String>{};
    return {
      for (final supertype in element.allSupertypes)
        for (final member in [
          ...supertype.element.methods,
          ...supertype.element.getters,
          ...supertype.element.setters,
          ...supertype.element.fields,
        ])
          if (member.name == target.name && !_isStatic(member)) ?keyOf(member, workspace, paths),
    }.toList();
  }
  return null;
}

bool _isStatic(Element element) => switch (element) {
  ExecutableElement(:final isStatic) => isStatic,
  FieldElement(:final isStatic) => isStatic,
  _ => false,
};

/// The declarations in [unit] that override [name] of the type at [type], with their lines.
List<({DeclKey key, int line})> overridesIn(
  ResolvedUnitResult unit,
  String rel,
  ({String path, String name}) type,
  String name,
  Workspace workspace,
) => [
  for (final declaration in unit.unit.declarations)
    if (_typeOf(declaration) case final t?)
      if (t.element case final element?)
        if (_instanceMember(t.members, name) case final token?)
          if (_isSubtypeOf(element, type, workspace))
            (
              key: (path: rel, container: t.name, name: name, constructor: false),
              line: unit.lineInfo.getLocation(token.offset).lineNumber,
            ),
];

class _Hit {
  _Hit(this.node, this.mark);

  final AstNode node;
  final String? mark;
  final keys = <DeclKey>{};
}

class _Collector extends RecursiveAstVisitor<void> {
  _Collector(this.keyFor);

  final DeclKey? Function(Element) keyFor;
  final found = <int, _Hit>{};

  void _add(int offset, AstNode node, Element? element, [String? mark]) {
    if (element == null) return;
    final key = keyFor(element);
    if (key == null) return;
    (found[offset] ??= _Hit(node, mark)).keys.add(key);
  }

  // A name in a doc comment is not a use.
  @override
  void visitComment(Comment node) {}

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (node.parent is ConstructorDeclaration || node.inDeclarationContext()) return;
    _add(node.offset, node, node.element);
  }

  @override
  void visitNamedType(NamedType node) {
    final mark = switch (node.parent) {
      ExtendsClause() => 'extends',
      ImplementsClause() => 'implements',
      WithClause() => 'with',
      MixinOnClause() || ExtensionOnClause() => 'on',
      _ => null,
    };
    _add(node.name.offset, node, node.element, mark);
    super.visitNamedType(node);
  }

  @override
  void visitConstructorName(ConstructorName node) {
    _add(node.name?.offset ?? node.type.name.offset, node, node.element);
    super.visitConstructorName(node);
  }

  @override
  void visitSuperConstructorInvocation(SuperConstructorInvocation node) {
    _add(node.constructorName?.offset ?? node.offset, node, node.element);
    super.visitSuperConstructorInvocation(node);
  }

  @override
  void visitRedirectingConstructorInvocation(RedirectingConstructorInvocation node) {
    _add(node.constructorName?.offset ?? node.offset, node, node.element);
    super.visitRedirectingConstructorInvocation(node);
  }

  @override
  void visitDotShorthandConstructorInvocation(DotShorthandConstructorInvocation node) {
    _add(node.constructorName.offset, node, node.element);
    super.visitDotShorthandConstructorInvocation(node);
  }

  @override
  void visitAnnotation(Annotation node) {
    final element = node.element;
    _add(node.name.offset, node, element);
    if (element is ConstructorElement) _add(node.name.offset, node, element.enclosingElement);
    super.visitAnnotation(node);
  }

  @override
  void visitExtensionOverride(ExtensionOverride node) {
    _add(node.name.offset, node, node.element);
    super.visitExtensionOverride(node);
  }

  @override
  void visitPatternField(PatternField node) {
    _add(node.name?.name?.offset ?? node.pattern.offset, node, node.element);
    super.visitPatternField(node);
  }

  @override
  void visitFieldFormalParameter(FieldFormalParameter node) {
    final element = node.declaredFragment?.element;
    if (element is FieldFormalParameterElement) _add(node.name.offset, node, element.field);
    super.visitFieldFormalParameter(node);
  }

  @override
  void visitAssignmentExpression(AssignmentExpression node) {
    _compound(node.leftHandSide, node);
    super.visitAssignmentExpression(node);
  }

  @override
  void visitPrefixExpression(PrefixExpression node) {
    _compound(node.operand, node);
    super.visitPrefixExpression(node);
  }

  @override
  void visitPostfixExpression(PostfixExpression node) {
    _compound(node.operand, node);
    super.visitPostfixExpression(node);
  }

  /// A write, or a read and a write, puts its elements on the assignment, not on the name being assigned.
  void _compound(Expression target, CompoundAssignmentExpression node) {
    final name = switch (target) {
      SimpleIdentifier() => target,
      PrefixedIdentifier() => target.identifier,
      PropertyAccess() => target.propertyName,
      _ => null,
    };
    if (name == null) return;
    _add(name.offset, name, node.readElement);
    _add(name.offset, name, node.writeElement);
  }
}

/// `Type.member`, a top-level name, or `main ("a test's name")` for a reference inside a test.
String enclosingLabel(AstNode node) {
  String? member;
  String? container;
  String? top;
  String? test;
  for (AstNode? n = node.parent; n != null; n = n.parent) {
    switch (n) {
      case MethodInvocation(methodName: SimpleIdentifier(name: 'test' || 'testWidgets' || 'group')) when test == null:
        final first = n.argumentList.arguments.firstOrNull;
        if (first is SimpleStringLiteral) test = first.value;
      case MethodDeclaration():
        member = n.name.lexeme;
      case ConstructorDeclaration():
        member = n.name?.lexeme ?? 'new';
      case FieldDeclaration():
        member = n.fields.variables.first.name.lexeme;
      case ClassDeclaration():
        container = n.namePart.typeName.lexeme;
      case MixinDeclaration():
        container = n.name.lexeme;
      case EnumDeclaration():
        container = n.namePart.typeName.lexeme;
      case ExtensionTypeDeclaration():
        container = n.namePart.typeName.lexeme;
      case ExtensionDeclaration():
        container = n.name?.lexeme ?? 'extension';
      case FunctionDeclaration(parent: CompilationUnit()):
        top = n.name.lexeme;
      case TopLevelVariableDeclaration():
        top = n.variables.variables.first.name.lexeme;
      case TypeAlias():
        top = n.name.lexeme;
      case Directive():
        top = n is PartOfDirective || n is PartDirective ? 'part' : 'import';
      default:
    }
  }
  final label = container != null ? [container, ?member].join('.') : top ?? '(top level)';
  if (test == null) return label;
  return '$label ("${test.length > 50 ? '${test.substring(0, 49)}…' : test}")';
}
