fn main() {
    #[cfg(windows)]
    {
        let mut res = winres::WindowsResource::new();
        res.set_icon("../../windows/runner/resources/app_icon.ico");
        res.set("ProductName", "Updater");
        res.set("FileDescription", "DropNet Updater");
        res.set("CompanyName", "Arijeet Das");
        res.set("LegalCopyright", "Copyright (C) 2026 Arijeet Das");
        res.compile().expect("failed to compile Windows resources for Updater");
    }
}
