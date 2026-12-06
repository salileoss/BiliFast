import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/syntactic_entity.dart';
import 'package:analyzer/dart/ast/token.dart';

/// A declared name, as `find` and `uses` see it.
class Decl {
  const Decl(this.kind, this.name, this.container, this.line);

  final String kind;

  final String name;

  /// The enclosing type's name, or '' for a top-level declaration.
  final String container;

  /// The line of the name itself.
  final int line;

  String get qualified => container.isEmpty ? name : '$container.$name';

  bool get isType => container.isEmpty && typeKinds.contains(kind);

  bool get isPrivate => name.startsWith('_');

  static const typeKinds = {'class', 'mixin', 'enum', 'extension', 'extension type', 'typedef'};

  List<Object> toJson() => [kind, name, container, line];

  static Decl fromJson(List<dynamic> json) =>
      Decl(json[0] as String, json[1] as String, json[2] as String, json[3] as int);
}

/// A directive that ties this file to another: `i`mport, `e`xport, `p`art or part `o`f.
class Link {
  const Link(this.kind, this.uri);

  final String kind;

  final String uri;
}

/// One line of an outline. A field line may carry several names, so `--public` can drop some.
class OutlineItem {
  OutlineItem({
    required this.prefix,
    required this.names,
    this.suffix = '',
    required this.start,
    required this.end,
    this.doc,
    this.members = const [],
  });

  final String prefix;

  /// Empty for a declaration without a name, such as an unnamed extension.
  final List<String> names;
  final String suffix;
  final int start;
  final int end;
  final String? doc;
  final List<OutlineItem> members;

  static bool isPrivateName(String name) => name.split('.').last.startsWith('_');

  /// The text of the line, or null when `--public` hides every name on it.
  String? text({required bool publicOnly}) {
    final shown = publicOnly ? names.where((n) => !isPrivateName(n)).toList() : names;
    if (names.isNotEmpty && shown.isEmpty) return null;
    return [if (prefix.isNotEmpty) prefix, if (shown.isNotEmpty) shown.join(', ')].join(' ') + suffix;
  }

  String get range => start == end ? '$start' : '$start-$end';
}

class FileSummary {
  FileSummary({
    required this.lines,
    required this.decls,
    required this.links,
    required this.identifiers,
    required this.outline,
    this.parseErrors = 0,
  });

  final int lines;
  final List<Decl> decls;
  final List<Link> links;

  /// Every identifier token in the code, outside comments and string text.
  final Set<String> identifiers;

  final List<OutlineItem> outline;

  /// Syntax errors the parser recovered from; the outline of such a file can be wrong.
  final int parseErrors;
}

int countLines(String content) {
  if (content.isEmpty) return 0;
  var lines = 1;
  for (var i = 0; i < content.length; i++) {
    if (content.codeUnitAt(i) == 10) lines++;
  }
  return content.endsWith('\n') ? lines - 1 : lines;
}

FileSummary summarize(String content, {String? path}) {
  final result = parseString(content: content, path: path, throwIfDiagnostics: false);
  return _Summarizer(content, result.unit, result.errors.length).run();
}

class _Summarizer {
  _Summarizer(this.content, this.unit, this.parseErrors);

  final String content;
  final CompilationUnit unit;
  final int parseErrors;
  final decls = <Decl>[];
  final outline = <OutlineItem>[];

  int lineOf(int offset) => unit.lineInfo.getLocation(offset).lineNumber;

  int endLine(AstNode node) => lineOf(node.end > node.offset ? node.end - 1 : node.offset);

  String text(SyntacticEntity? entity) {
    if (entity == null) return '';
    return collapse(content.substring(entity.offset, entity.end));
  }

  FileSummary run() {
    final links = <Link>[];
    void link(String kind, StringLiteral? uri) {
      final value = uri?.stringValue;
      if (value != null) links.add(Link(kind, value));
    }

    for (final directive in unit.directives) {
      switch (directive) {
        case ImportDirective():
          link('i', directive.uri);
          for (final c in directive.configurations) {
            link('i', c.uri);
          }
        case ExportDirective():
          link('e', directive.uri);
          for (final c in directive.configurations) {
            link('e', c.uri);
          }
        case PartDirective():
          link('p', directive.uri);
        case PartOfDirective():
          link('o', directive.uri);
        default:
      }
    }
    for (final declaration in unit.declarations) {
      _declaration(declaration);
    }
    final identifiers = <String>{};
    for (Token? t = unit.beginToken; t != null && !t.isEof; t = t.next) {
      // `.new` names an unnamed constructor, as in a tear-off or `.new()`, though `new` is a keyword.
      if (t.isIdentifier || (t.lexeme == 'new' && t.previous?.type == TokenType.PERIOD)) identifiers.add(t.lexeme);
    }
    return FileSummary(
      lines: countLines(content),
      decls: decls,
      links: links,
      identifiers: identifiers,
      outline: outline,
      parseErrors: parseErrors,
    );
  }

  void _decl(String kind, Token name, [String container = '']) {
    decls.add(Decl(kind, name.lexeme, container, lineOf(name.offset)));
  }

  void _top(AnnotatedNode node, String prefix, String? name, String suffix, {List<OutlineItem> members = const []}) {
    outline.add(
      OutlineItem(
        prefix: prefix,
        names: [?name],
        suffix: suffix,
        start: lineOf(node.offset),
        end: endLine(node),
        doc: docSentence(node.documentationComment),
        members: members,
      ),
    );
  }

  void _declaration(CompilationUnitMember node) {
    switch (node) {
      case ClassDeclaration():
        final name = node.namePart.typeName;
        _decl('class', name);
        final modifiers = [
          node.abstractKeyword,
          node.sealedKeyword,
          node.baseKeyword,
          node.interfaceKeyword,
          node.finalKeyword,
          node.mixinKeyword,
        ].whereType<Token>().map((t) => t.lexeme);
        _top(
          node,
          [...modifiers, 'class'].join(' '),
          name.lexeme,
          _namePart(node.namePart) + _clauses(node.extendsClause, node.withClause, node.implementsClause),
          members: _members(name.lexeme, node.body.members),
        );
      case MixinDeclaration():
        _decl('mixin', node.name);
        final on = node.onClause;
        _top(
          node,
          node.baseKeyword == null ? 'mixin' : 'base mixin',
          node.name.lexeme,
          text(node.typeParameters) +
              (on == null ? '' : ' on ${on.superclassConstraints.map<String>(text).join(', ')}') +
              _clauses(null, null, node.implementsClause),
          members: _members(node.name.lexeme, node.body.members),
        );
      case EnumDeclaration():
        final name = node.namePart.typeName;
        _decl('enum', name);
        final constants = node.body.constants;
        for (final c in constants) {
          _decl('enum value', c.name, name.lexeme);
        }
        _top(
          node,
          'enum',
          name.lexeme,
          _namePart(node.namePart) + _clauses(null, node.withClause, node.implementsClause),
          members: [
            if (constants.isNotEmpty)
              OutlineItem(
                prefix: 'values',
                names: [for (final c in constants) c.name.lexeme],
                start: lineOf(constants.first.offset),
                end: endLine(constants.last),
              ),
            ..._members(name.lexeme, node.body.members),
          ],
        );
      case ExtensionDeclaration():
        final on = node.onClause;
        final extended = on == null ? '' : text(on.extendedType);
        final name = node.name;
        if (name != null) _decl('extension', name);
        _top(
          node,
          'extension',
          name?.lexeme,
          '${text(node.typeParameters)}${on == null ? '' : ' on $extended'}',
          members: _members(name?.lexeme ?? '<on $extended>', node.body.members),
        );
      case ExtensionTypeDeclaration():
        final name = node.namePart.typeName;
        _decl('extension type', name);
        _top(
          node,
          'extension type',
          name.lexeme,
          _namePart(node.namePart) + _clauses(null, null, node.implementsClause),
          members: _members(name.lexeme, node.body.members),
        );
      case ClassTypeAlias():
        _decl('class', node.name);
        _top(
          node,
          'class',
          node.name.lexeme,
          '${text(node.typeParameters)} = ${text(node.superclass)}'
              '${_clauses(null, node.withClause, node.implementsClause)}',
        );
      case FunctionTypeAlias():
        _decl('typedef', node.name);
        final returnType = node.returnType == null ? '' : '${text(node.returnType)} ';
        _top(
          node,
          'typedef',
          node.name.lexeme,
          '${text(node.typeParameters)} = ${returnType}Function${params(node.parameters)}',
        );
      case GenericTypeAlias():
        _decl('typedef', node.name);
        _top(node, 'typedef', node.name.lexeme, '${text(node.typeParameters)} = ${text(node.type)}');
      case FunctionDeclaration():
        final fn = node.functionExpression;
        final kind = node.isGetter
            ? 'getter'
            : node.isSetter
            ? 'setter'
            : 'function';
        _decl(kind, node.name);
        final returnType = text(node.returnType);
        _top(
          node,
          [kind, if (returnType.isNotEmpty) returnType].join(' '),
          node.name.lexeme,
          node.isGetter ? '' : '${text(fn.typeParameters)}${params(fn.parameters)}',
        );
      case TopLevelVariableDeclaration():
        final list = node.variables;
        for (final v in list.variables) {
          _decl('variable', v.name);
        }
        outline.add(
          OutlineItem(
            prefix: ['variable', ..._variableHead(list)].join(' '),
            names: [for (final v in list.variables) v.name.lexeme],
            start: lineOf(node.offset),
            end: endLine(node),
            doc: docSentence(node.documentationComment),
          ),
        );
    }
  }

  String _namePart(ClassNamePart part) {
    final typeParameters = text(part.typeParameters);
    if (part is PrimaryConstructorDeclaration) {
      final name = part.constructorName;
      return '$typeParameters${name == null ? '' : '.${name.name.lexeme}'}${params(part.formalParameters)}';
    }
    return typeParameters;
  }

  String _clauses(ExtendsClause? extendsClause, WithClause? withClause, ImplementsClause? implementsClause) {
    return [
      if (extendsClause != null) ' extends ${text(extendsClause.superclass)}',
      if (withClause != null) ' with ${withClause.mixinTypes.map<String>(text).join(', ')}',
      if (implementsClause != null) ' implements ${implementsClause.interfaces.map<String>(text).join(', ')}',
    ].join();
  }

  List<String> _variableHead(VariableDeclarationList list) => [
    if (list.lateKeyword != null) 'late',
    if (list.keyword != null) list.keyword!.lexeme,
    if (list.type != null) text(list.type),
  ];

  List<OutlineItem> _members(String container, NodeList<ClassMember> members) {
    final items = <OutlineItem>[];
    String? lastFieldHead;
    for (final member in members) {
      String? fieldHead;
      switch (member) {
        case FieldDeclaration():
          final list = member.fields;
          for (final v in list.variables) {
            _decl('field', v.name, container);
          }
          fieldHead = [
            if (member.isStatic) 'static',
            if (member.abstractKeyword != null) 'abstract',
            if (member.externalKeyword != null) 'external',
            if (member.covariantKeyword != null) 'covariant',
            ..._variableHead(list),
          ].join(' ');
          final names = [for (final v in list.variables) v.name.lexeme];
          // A run of fields with the same type and modifiers reads as one line: `final double width, height`.
          if (fieldHead == lastFieldHead) {
            final last = items.removeLast();
            items.add(
              OutlineItem(prefix: fieldHead, names: [...last.names, ...names], start: last.start, end: endLine(member)),
            );
          } else {
            items.add(OutlineItem(prefix: fieldHead, names: names, start: lineOf(member.offset), end: endLine(member)));
          }
        case ConstructorDeclaration():
          final name = member.name;
          final at = name ?? member.typeName?.token ?? member.firstTokenAfterCommentAndMetadata;
          decls.add(Decl('constructor', name?.lexeme ?? 'new', container, lineOf(at.offset)));
          items.add(
            OutlineItem(
              prefix: [
                if (member.externalKeyword != null) 'external',
                if (member.constKeyword != null) 'const',
                if (member.factoryKeyword != null) 'factory',
              ].join(' '),
              names: [name == null ? container : '$container.${name.lexeme}'],
              suffix: params(member.parameters),
              start: lineOf(member.offset),
              end: endLine(member),
            ),
          );
        case MethodDeclaration():
          _decl(
            member.isGetter
                ? 'getter'
                : member.isSetter
                ? 'setter'
                : member.isOperator
                ? 'operator'
                : 'method',
            member.name,
            container,
          );
          final returnType = text(member.returnType);
          items.add(
            OutlineItem(
              prefix: [
                if (member.externalKeyword != null) 'external',
                if (member.isStatic) 'static',
                if (returnType.isNotEmpty) returnType,
                if (member.isGetter) 'get',
                if (member.isSetter) 'set',
                if (member.isOperator) 'operator',
              ].join(' '),
              names: [member.name.lexeme],
              suffix: member.isGetter ? '' : '${text(member.typeParameters)}${params(member.parameters)}',
              start: lineOf(member.offset),
              end: endLine(member),
            ),
          );
        default:
      }
      lastFieldHead = fieldHead;
    }
    return items;
  }

  String params(FormalParameterList? list) {
    if (list == null) return '';
    final positional = <String>[];
    final optional = <String>[];
    var named = false;
    for (final p in list.parameters) {
      final source = collapse(
        content.substring(p.firstTokenAfterCommentAndMetadata.offset, p.defaultClause?.offset ?? p.end),
      );
      if (p.isRequiredPositional) {
        positional.add(source);
      } else {
        optional.add(source);
        named = p.isNamed;
      }
    }
    return '(${[...positional, if (optional.isNotEmpty) named ? '{${optional.join(', ')}}' : '[${optional.join(', ')}]'].join(', ')})';
  }
}

final _space = RegExp(r'\s+');
final _afterOpen = RegExp(r'([(\[{<]) ');
final _beforeClose = RegExp(r' ?,? ?([)\]}>])');

/// Source text on one line, as `dart format` would print it there.
String collapse(String source) => source
    .trim()
    .replaceAll(_space, ' ')
    .replaceAllMapped(_afterOpen, (m) => m[1]!)
    .replaceAllMapped(_beforeClose, (m) => m[1]!);

final _sentenceEnd = RegExp(r'[.!?](?=\s|$)|[。！？]');
final _docLink = RegExp(r'\[([^\]\[]+)\](?!\()');

/// The first sentence of a doc comment, cut at 80 characters.
String? docSentence(Comment? comment) {
  if (comment == null) return null;
  final lines = <String>[];
  for (final token in comment.tokens) {
    final lexeme = token.lexeme;
    final raw = lexeme.startsWith('///')
        ? [lexeme.substring(3)]
        : lexeme.replaceFirst(RegExp(r'^/\*\*'), '').replaceFirst(RegExp(r'\*/$'), '').split('\n');
    for (var line in raw) {
      line = line.trim();
      if (line.startsWith('*')) line = line.substring(1).trim();
      lines.add(line);
    }
  }
  final paragraph = lines.skipWhile((l) => l.isEmpty).takeWhile((l) => l.isNotEmpty).toList();
  if (paragraph.isEmpty) return null;
  var text = paragraph.join(' ').replaceAllMapped(_docLink, (m) => m[1]!);
  final end = _sentenceEnd.firstMatch(text);
  if (end != null) text = text.substring(0, end.end);
  if (text.length > 80) text = '${text.substring(0, 79).trimRight()}…';
  return text;
}
