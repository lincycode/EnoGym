import '../catalog/program_templates.dart';
import 'exercise.dart';

class ProgramPreviewDay {
  const ProgramPreviewDay(this.name, this.entries, this.weekday, this.ladders);

  final String name;
  final List<(Exercise, ProgramExercise)> entries;
  final List<List<String>> ladders;
  Iterable<(Exercise, int)> get exercises => entries.map((e) => (e.$1, e.$2.sets));
  final int? weekday;

  String get identity => '$name|${entries.map((e) => '${e.$1.id}:${e.$2.sets}:${e.$2.reps}:${e.$2.repsMax}:${e.$2.sec}:${e.$2.rest}:${e.$2.superset}').join(',')}';
}

class ProgramPreview {
  const ProgramPreview(this.template, this.days, this.missing);

  final ProgramTemplate template;
  final List<ProgramPreviewDay> days;
  final List<String> missing;

  bool get canApply => missing.isEmpty && days.isNotEmpty && days.every((d) => d.exercises.isNotEmpty);
  int get routineCount => days.map((d) => d.identity).toSet().length;
}

ProgramPreview resolveProgramTemplate(ProgramTemplate template, Exercise? Function(String) match) {
  final missing = <String>{};
  final days = <ProgramPreviewDay>[];
  for (final day in template.days) {
    final exercises = <String, (Exercise, ProgramExercise)>{};
    for (final entry in day.entries) {
      final name = entry.name;
      final exercise = match(name);
      if (exercise == null) {
        missing.add(name);
      } else {
        exercises.putIfAbsent(exercise.id, () => (exercise, entry));
      }
    }
    days.add(ProgramPreviewDay(day.name, List.unmodifiable(exercises.values), day.weekday, day.ladders));
  }
  return ProgramPreview(template, List.unmodifiable(days), List.unmodifiable(missing));
}
