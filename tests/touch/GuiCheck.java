package org.lwjgl.sdl;

import org.lwjgl.system.MemoryStack;
import static org.lwjgl.sdl.SDLEvents.*;
import static org.lwjgl.sdl.SDLVideo.*;

public class GuiCheck {
    private static void set(String field,Object value) throws Exception {
        var f = SDL3Bridge.class.getDeclaredField(field);
        f.setAccessible(true);
        f.set(null,value);
    }
    public static void main(String[] args) throws Exception {
        if(!SDLInit.SDL_Init(SDLInit.SDL_INIT_VIDEO)) throw new AssertionError(SDLError.SDL_GetError());
        for(int w:new int[]{667,1335,2670,939}) {
            int h=w==939?1335:Math.round(w*939f/1335);
            long window=SDL_CreateWindow("GUI",w,h,SDL_WINDOW_HIDDEN);
            assert window!=0 : SDLError.SDL_GetError();
            set("inputWindow",window);
            set("inputWindowId",SDL_GetWindowID(window));
            SDL_FlushEvents(SDL_EVENT_FIRST,SDL_EVENT_LAST);
            SDL3Bridge.onInput(7,0,42,0,0,.25f,.75f);
            SDL3Bridge.onInput(7,2,42,0,0,.5f,.25f);
            SDL3Bridge.onInput(7,w==939?3:1,42,0,0,.5f,.25f);
            int presses=0, releases=0, drags=0;
            try(MemoryStack stack=MemoryStack.stackPush()) {
                SDL_Event e=SDL_Event.calloc(stack);
                while(SDL_PollEvent(e)) {
                    assert e.type()<SDL_EVENT_FINGER_DOWN || e.type()>SDL_EVENT_FINGER_CANCELED;
                    if(e.type()==SDL_EVENT_MOUSE_BUTTON_DOWN) {
                        presses++;
                        assert e.button().x()==w*.25f && e.button().y()==h*.75f;
                    }
                    if(e.type()==SDL_EVENT_MOUSE_MOTION && e.motion().state()==1) drags++;
                    if(e.type()==SDL_EVENT_MOUSE_BUTTON_UP) {
                        releases++;
                        assert e.button().x()==w*.5f && e.button().y()==h*.25f;
                    }
                }
            }
            assert presses==1 && releases==1 && drags==1 : presses+"/"+releases+"/"+drags;
            // The native Esc button sends GLFW_KEY_ESCAPE once in each direction.
            SDL3Bridge.onInput(2,256,0,1,0,0,0);
            SDL3Bridge.onInput(2,256,0,0,0,0,0);
            try (MemoryStack stack=MemoryStack.stackPush()) {
                SDL_Event e=SDL_Event.calloc(stack);
                for(int type:new int[]{SDL_EVENT_KEY_DOWN, SDL_EVENT_KEY_UP}) {
                    assert SDL_PollEvent(e) && e.type()==type;
                    assert e.key().windowID()==SDL_GetWindowID(window);
                    assert e.key().scancode()==SDLScancode.SDL_SCANCODE_ESCAPE;
                    assert e.key().key()==27 && !e.key().repeat();
                }
                assert !SDL_PollEvent(e);
            }
            // TouchController.json binds GLFW F3 and L in one button.
            // A cancelled hold must release both keys just like a normal release.
            for (int pass=0; pass<2; pass++) {
                int[] glfw={292,76,76,292};
                int f3=SDLScancode.SDL_SCANCODE_F3, l=SDLScancode.SDL_SCANCODE_L;
                try (MemoryStack stack=MemoryStack.stackPush()) {
                    SDL_Event e=SDL_Event.calloc(stack);
                    for (int i=0; i<4; i++) {
                        SDL3Bridge.onInput(2,glfw[i],0,i<2 ? 1 : 0,0,0,0);
                        assert SDL_PollEvent(e);
                        assert e.type()==(i<2 ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP);
                        assert e.key().scancode()==((i==0 || i==3) ? f3 : l);
                        assert !e.key().repeat();
                        var state=SDLKeyboard.SDL_GetKeyboardState();
                        assert (state.get(f3)!=0)==(i<3);
                        assert (state.get(l)!=0)==(i==1);
                        assert !SDL_PollEvent(e);
                    }
                }
            }
            SDL_DestroyWindow(window);
        }
        SDLInit.SDL_Quit();
        System.out.println("SDL virtual display: menu press, drag, release and cancel, 4 sizes, Esc and F3+L down/up with no duplicate events passed");
    }
}
