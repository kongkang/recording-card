/// 录音卡触感反馈统一封装：在主界面、状态弹层、开关控件点击与结果完成时提供清晰震动反馈。
library;

import 'package:flutter/services.dart';

class RCHaptics {
  const RCHaptics._();

  static void light() {
    try {
      HapticFeedback.lightImpact();
    } on Object catch (_) {}
  }

  static void medium() {
    try {
      HapticFeedback.mediumImpact();
    } on Object catch (_) {}
  }

  static void heavy() {
    try {
      HapticFeedback.heavyImpact();
    } on Object catch (_) {}
  }

  static void selection() {
    try {
      HapticFeedback.selectionClick();
    } on Object catch (_) {}
  }

  static void success() {
    try {
      HapticFeedback.mediumImpact();
    } on Object catch (_) {}
  }

  static void error() {
    try {
      HapticFeedback.heavyImpact();
    } on Object catch (_) {}
  }
}
