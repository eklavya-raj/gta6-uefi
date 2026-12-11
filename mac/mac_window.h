// native macOS window, input and presentation for the gta6 port
#ifndef MAC_WINDOW_H
#define MAC_WINDOW_H

// --- implemented by mac_main.c, called from the Cocoa side -----------------
void mac_frame_tick(double dt);   // advance sim + draw one frame
void mac_input_key(int vk, int down);            // Apple virtual keycode
void mac_input_modifier(int which, int down);    // 0 = ctrl, 1 = shift
void mac_input_mouse_move(double dx, double dy);
void mac_input_mouse_button(int button, int down); // 0 left, 1 right
void mac_input_wheel(double dy);
void mac_input_focus(int focused);

// --- implemented by mac_window.m, called from mac_main.c -------------------
int  mac_window_open(int width, int height, const char *title);
void mac_window_run(void);
void mac_window_close(void);
void mac_present(const unsigned int *fb, int width, int height);
double mac_time_seconds(void);
int  mac_metal_selftest(void);

#endif
