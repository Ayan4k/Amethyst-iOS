#include "../../Natives/TouchContacts.h"
#include <assert.h>
#include <stdio.h>
int main(void) {
    AMContacts a = {0};
    AMContact c;
    int last = 0;
    for (unsigned pass=0; pass<1000; pass++) {
        double w=pass%2 ? 669 : 951, h=pass%2 ? 951 : 669;
        for (int i=1; i<=10; i++) {
            assert(AMContactUpdate(&a,i,AMDown,w*.25,h*.75,w,h,&c));
            assert(c.id==++last && c.x==.25f && c.y==.75f);
            assert(!AMContactUpdate(&a,i,AMDown,0,0,w,h,&c));
        }
        for (int i=10; i; i--) {
            assert(AMContactUpdate(&a,i,AMMotion,-10,h+1,w,h,&c));
            assert(c.x==0 && c.y==1 && c.id==last-10+i);
            assert(!AMContactUpdate(&a,i,AMMotion,-10,h+1,w,h,&c));
            assert(AMContactUpdate(&a,i,i%2?AMCancel:AMUp,0,0,0,0,&c));
            assert(!AMContactUpdate(&a,i,AMUp,0,0,w,h,&c));
            assert(!AMContactUpdate(&a,i,AMMotion,0,0,w,h,&c));
        }
    }
    assert(!AMContactUpdate(&a,1,AMDown,NAN,1,1,1,&c));
    puts("10000 contacts: stable IDs, concurrent motion, duplicate suppression, cancellation, orientation, clamping passed");
}
