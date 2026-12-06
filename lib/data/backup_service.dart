// lib/data/backup_service.dart — экспорт/импорт всей БД в JSON.
// Экспорт: читаем все 5 таблиц → вложенный JSON (без id, связи по вложенности).
// Импорт: добавим следующим шагом.

import 'dart:convert';

import 'package:drift/drift.dart';

import 'database.dart' as db;

class BackupService {
  BackupService(this._db);

  final db.AppDatabase _db;

  /// Формат бэкапа. Меняется при изменении схемы JSON.
  static const String formatName = 'garage-backup';
  static const int formatVersion = 1;

  // ----------------------------------------------------------
  // ЭКСПОРТ: вся БД → JSON-строка (pretty-printed).
  // ----------------------------------------------------------
  Future<String> exportToJson() async {
    // 1) Проекты (сортируем по id — детерминированный вывод).
    final projectRows = await (_db.select(
      _db.projects,
    )..orderBy([(t) => OrderingTerm.asc(t.id)])).get();

    final projectsJson = <Map<String, dynamic>>[];

    for (final p in projectRows) {
      // 2) Журнал проекта.
      final entryRows =
          await (_db.select(_db.journalEntries)
                ..where((t) => t.projectId.equals(p.id))
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .get();

      final entriesJson = <Map<String, dynamic>>[];
      for (final e in entryRows) {
        // 3) Фото записи.
        final photoRows =
            await (_db.select(_db.entryPhotos)
                  ..where((t) => t.entryId.equals(e.id))
                  ..orderBy([(t) => OrderingTerm.asc(t.id)]))
                .get();

        entriesJson.add({
          'content': e.content,
          'createdAt': e.createdAt.toIso8601String(),
          'updatedAt': e.updatedAt.toIso8601String(),
          'photos': photoRows
              .map(
                (ph) => {
                  'dataBase64': base64Encode(ph.data),
                  'createdAt': ph.createdAt.toIso8601String(),
                },
              )
              .toList(),
        });
      }

      // 4) Материалы проекта.
      final materialRows =
          await (_db.select(_db.materialItems)
                ..where((t) => t.projectId.equals(p.id))
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .get();

      final materialsJson = materialRows
          .map(
            (m) => {
              'name': m.name,
              'quantity': m.quantity,
              'unit': m.unit,
              'price': m.price,
              'status': m.status,
              'notes': m.notes,
              'createdAt': m.createdAt.toIso8601String(),
              'updatedAt': m.updatedAt.toIso8601String(),
            },
          )
          .toList();

      // 5) Ссылки проекта.
      final linkRows =
          await (_db.select(_db.links)
                ..where((t) => t.projectId.equals(p.id))
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .get();

      final linksJson = linkRows
          .map(
            (l) => {
              'url': l.url,
              'title': l.title,
              'notes': l.notes,
              'createdAt': l.createdAt.toIso8601String(),
              'updatedAt': l.updatedAt.toIso8601String(),
            },
          )
          .toList();

      projectsJson.add({
        'title': p.title,
        'description': p.description,
        'status': p.status,
        'coverImage': p.coverImage,
        'createdAt': p.createdAt.toIso8601String(),
        'updatedAt': p.updatedAt.toIso8601String(),
        'journalEntries': entriesJson,
        'materials': materialsJson,
        'links': linksJson,
      });
    }

    final root = <String, dynamic>{
      'format': formatName,
      'version': formatVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'projects': projectsJson,
    };

    return const JsonEncoder.withIndent('  ').convert(root);
  }

  // ----------------------------------------------------------
  // ИМПОРТ: JSON-строка → новые записи в БД (в транзакции).
  // Проекты ДОБАВЛЯЮТСЯ к существующим (не замена).
  // При любой ошибке — откат, БД не меняется.
  // ----------------------------------------------------------
  Future<ImportResult> importFromJson(String jsonText) async {
    // 1) Парсим и валидируем формат.
    final dynamic decoded;
    try {
      decoded = jsonDecode(jsonText);
    } catch (e) {
      throw FormatException('Это не JSON: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Корень JSON — не объект');
    }
    if (decoded['format'] != formatName) {
      throw const FormatException('Это не бэкап Garage');
    }
    final version = decoded['version'];
    if (version is! int || version > formatVersion) {
      throw FormatException(
        'Версия бэкапа не поддерживается (ожидается ≤ $formatVersion)',
      );
    }

    final projects = decoded['projects'];
    if (projects is! List) {
      throw const FormatException('Нет массива projects');
    }

    var projectsCount = 0;
    var entriesCount = 0;
    var photosCount = 0;
    var materialsCount = 0;
    var linksCount = 0;

    // Страховка: на всякий случай убеждаемся, что FK включены.
    // (beforeOpen это делает, но при веб-перезапусках бывает, что PRAGMA
    // слетает на новой сессии.)
    await _db.customStatement('PRAGMA foreign_keys = ON');

    // 2) Всё в одной транзакции — либо всё, либо ничего.
    await _db.transaction(() async {
      for (final p in projects) {
        if (p is! Map<String, dynamic>) continue;

        final now = DateTime.now();
        final newProjectId = await _db
            .into(_db.projects)
            .insert(
              db.ProjectsCompanion.insert(
                title: _asString(p['title']),
                description: Value(_asString(p['description'])),
                status: Value(_asString(p['status'], fallback: 'idea')),
                coverImage: Value(_asStringOrNull(p['coverImage'])),
                createdAt: _asDate(p['createdAt']) ?? now,
                updatedAt: _asDate(p['updatedAt']) ?? now,
              ),
            );
        projectsCount++;

        // Журнал.
        final entries = p['journalEntries'];
        if (entries is List) {
          for (final e in entries) {
            if (e is! Map<String, dynamic>) continue;

            final newEntryId = await _db
                .into(_db.journalEntries)
                .insert(
                  db.JournalEntriesCompanion.insert(
                    projectId: newProjectId,
                    content: _asString(e['content']),
                    createdAt: _asDate(e['createdAt']) ?? now,
                    updatedAt: _asDate(e['updatedAt']) ?? now,
                  ),
                );
            entriesCount++;

            // Фото записи.
            final photos = e['photos'];
            if (photos is List) {
              for (final ph in photos) {
                if (ph is! Map<String, dynamic>) continue;
                final b64 = ph['dataBase64'];
                if (b64 is! String || b64.isEmpty) continue;
                final Uint8List bytes;
                try {
                  bytes = base64Decode(b64);
                } catch (_) {
                  continue; // битое фото — пропускаем, не рушим импорт
                }
                await _db
                    .into(_db.entryPhotos)
                    .insert(
                      db.EntryPhotosCompanion.insert(
                        entryId: newEntryId,
                        data: bytes,
                        createdAt: _asDate(ph['createdAt']) ?? now,
                      ),
                    );
                photosCount++;
              }
            }
          }
        }

        // Материалы.
        final materials = p['materials'];
        if (materials is List) {
          for (final m in materials) {
            if (m is! Map<String, dynamic>) continue;
            await _db
                .into(_db.materialItems)
                .insert(
                  db.MaterialItemsCompanion.insert(
                    projectId: newProjectId,
                    name: _asString(m['name']),
                    quantity: Value(_asInt(m['quantity'], fallback: 1)),
                    unit: Value(_asString(m['unit'], fallback: 'шт')),
                    price: Value(_asDoubleOrNull(m['price'])),
                    status: Value(_asString(m['status'], fallback: 'need')),
                    notes: Value(_asString(m['notes'])),
                    createdAt: _asDate(m['createdAt']) ?? now,
                    updatedAt: _asDate(m['updatedAt']) ?? now,
                  ),
                );
            materialsCount++;
          }
        }

        // Ссылки.
        final links = p['links'];
        if (links is List) {
          for (final l in links) {
            if (l is! Map<String, dynamic>) continue;
            await _db
                .into(_db.links)
                .insert(
                  db.LinksCompanion.insert(
                    projectId: newProjectId,
                    url: _asString(l['url']),
                    title: Value(_asString(l['title'])),
                    notes: Value(_asString(l['notes'])),
                    createdAt: _asDate(l['createdAt']) ?? now,
                    updatedAt: _asDate(l['updatedAt']) ?? now,
                  ),
                );
            linksCount++;
          }
        }
      }
    });

    // Принудительный flush для веба: drift на вебе иногда не сбрасывает
    // транзакцию в IndexedDB сразу. Этот запрос заставляет его завершить
    // запись, чтобы при перезагрузке вкладки база не осталась битой.
    await _db.customSelect('SELECT 1').get();

    return ImportResult(
      projects: projectsCount,
      entries: entriesCount,
      photos: photosCount,
      materials: materialsCount,
      links: linksCount,
    );
  }

  // --- хелперы для безопасного парсинга -------------------

  static String _asString(dynamic v, {String fallback = ''}) {
    return v is String ? v : fallback;
  }

  static String? _asStringOrNull(dynamic v) {
    return v is String && v.isNotEmpty ? v : null;
  }

  static int _asInt(dynamic v, {int fallback = 0}) {
    if (v is int) return v;
    if (v is double) return v.toInt();
    return fallback;
  }

  static double? _asDoubleOrNull(dynamic v) {
    if (v is num) return v.toDouble();
    return null;
  }

  static DateTime? _asDate(dynamic v) {
    if (v is String) return DateTime.tryParse(v);
    return null;
  }
}

/// Результат импорта — сколько чего создано.
class ImportResult {
  const ImportResult({
    required this.projects,
    required this.entries,
    required this.photos,
    required this.materials,
    required this.links,
  });

  final int projects;
  final int entries;
  final int photos;
  final int materials;
  final int links;

  @override
  String toString() =>
      'Проектов: $projects, записей: $entries, фото: $photos, '
      'материалов: $materials, ссылок: $links';
}
