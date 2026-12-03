import 'dart:typed_data';

import 'package:hive_ce/hive_ce.dart';

import '../models.dart';

@GenerateAdapters([
  AdapterSpec<DataWidgetProperties>(),
  AdapterSpec<Settings>(),
  AdapterSpec<DataType>(),
  AdapterSpec<Tuple2Double>(),
  AdapterSpec<OverlayProfile>(),
  AdapterSpec<FirebaseConfig>(),
  AdapterSpec<ChartWidgetProperties>(),
])
part 'hive_adapters.g.dart';
