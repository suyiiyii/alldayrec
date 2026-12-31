#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "desktop_bridge.h"
#include "win32_window.h"

// Top-level Win32 window hosting the AllDayRec Flutter launcher view and
// native DesktopBridge (tray, close-to-tray, sleep lock, job object, shell).
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Native Windows host bridge attached to this window and Flutter messenger.
  std::unique_ptr<DesktopBridge> desktop_bridge_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
